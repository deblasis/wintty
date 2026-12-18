using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Ghostty.Core.Tabs;
using Ghostty.Core.Windows;
using Ghostty.Panes;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Ghostty.Testing;

/// <summary>
/// The opt-in in-process test seam: one named pipe inside Wintty whose
/// newline-delimited JSON commands drive the REAL input handlers -- the tab
/// manager ops and the vertical strip's drag engine -- on the UI thread.
/// No OS input is synthesized, nothing is focused, and the user can be using
/// the machine while a script drives the app.
///
/// What the seam grants, stated plainly, because it is no longer only "drive
/// its UI": send-text hands arbitrary bytes to a live shell, which is
/// arbitrary command execution as the user, and the read ops report tab
/// titles and working directories. Whoever can talk to this pipe can do
/// both. Everything below follows from taking that seriously.
///
/// Three gates, none of which is the pipe's name:
///
/// 1. The build. Nothing in here exists unless TESTSEAM is defined, which
///    Debug does and a shipping Release does not (windows/Directory.Build.props,
///    the same shape demo mode uses). A user's install carries zero seam bytes,
///    so the rest of this only concerns machines that build the seam in.
/// 2. The environment. WINTTY_TEST_SEAM must hold a 32-character hex session
///    token -- not "1", not "true". The token is the credential and the pipe
///    is named after it, so a process that did not launch this app cannot
///    guess the name, and cannot take the name first either (see below).
///    Rejecting the weak spellings is deliberate: an operator who sets "1"
///    gets no seam rather than a seam anybody can reach.
/// 3. The ACL. PipeOptions.CurrentUserOnly, so the pipe's DACL is one ACE for
///    the launching user. Without it .NET's default DACL grants Everyone AND
///    ANONYMOUS LOGON generic read, which is enough for any other account on
///    the box -- or an authenticated peer over SMB, since named pipes are
///    reachable as \\host\pipe\name -- to occupy the single server instance
///    and shut the seam down. Not enough to send commands (the default grants
///    no write), but a denial of service reachable from off the machine.
///
/// send-text carries a fourth gate of its own, WINTTY_TEST_SEAM_INPUT=1,
/// because "move this tab" and "run this command in my shell" should not be
/// the same permission.
///
/// What none of this defends against: a process already running as this user
/// at medium integrity. It can read the token out of this process's
/// environment block, and could equally well inject a thread. That is the
/// same-user bar every dev tool on the box clears, and it is the honest
/// boundary. A LOWER integrity process of the same user -- a sandboxed
/// browser tab -- is outside it: the pipe has no explicit label, so it sits
/// at medium and the no-write-up policy refuses its commands.
///
/// The pipe serves one client at a time; a second command connection waits
/// for the first to hang up. A second opted-in process with a different token
/// gets a different name and runs alongside. A name collision now means
/// something took the token's name first, which cannot happen by accident;
/// the server goes quiet rather than hot-spinning on a name it can never
/// take, and the driver's connect times out.
///
/// Protocol: each request is one line of JSON, {"op": "...", ...args}; each
/// response is one line, {"ok": true, ...} or {"ok": false, "error": "..."}.
/// Requests are length-capped (see MaxRequestBytes). Commands marshal to the
/// UI thread and every ack answers after the work settled, so a driver never
/// races the app.
///
/// One window is served (the first): the spike scenario is a single window.
/// Multi-window routing is hardening, not architecture.
/// </summary>
internal static class TestSeam
{
#if TESTSEAM
    private const string EnvVar = "WINTTY_TEST_SEAM";

    /// <summary>
    /// The second opt-in, for send-text alone. Everything else the seam does
    /// moves chrome or reports state; send-text runs commands as the user, so
    /// a harness that only drags tabs should not be carrying that power.
    /// </summary>
    private const string InputEnvVar = "WINTTY_TEST_SEAM_INPUT";

    /// <summary>
    /// The pipe is named after the session token, so the name is a secret
    /// rather than a well-known address. A squatter cannot pre-create a name
    /// it cannot guess, which is the half of squatting that silences the app;
    /// the client's own CurrentUserOnly and its token cover the other half.
    /// </summary>
    private const string PipeNamePrefix = "wintty-test-seam-";

    /// <summary>
    /// 128 bits, hex. The length is exact and the alphabet is closed, which
    /// is also what keeps the pipe name well-formed: no separator, no
    /// traversal, nothing a caller-supplied string could smuggle into it.
    /// </summary>
    internal const int TokenLength = 32;

    /// <summary>
    /// The ceiling on one request line.
    ///
    /// StreamReader.ReadLineAsync has no ceiling: it grows until a newline
    /// arrives, so a client that sends bytes and never a newline walks this
    /// process out of memory. The largest honest request is a seed-tabs title
    /// list, three orders of magnitude under this; the cap is far above every
    /// harness and far below anything that hurts.
    /// </summary>
    private const int MaxRequestBytes = 64 * 1024;

    private static CancellationTokenSource? _lifetime;
    private static int _started;
    private static string? _pipeName;
    private static string? _tokenDigest;
    private static bool _inputAllowed;

    /// <summary>
    /// Called once per window from the MainWindow constructor. The first
    /// window in a seam-enabled process wins; later windows are no-ops. The
    /// server dies with that window (the app closes with it).
    /// </summary>
    internal static void Start(MainWindow window)
    {
        // The gate reads before anything else happens, and it demands a real
        // session token: an unset, empty, "0", "1" or "true" value is off.
        var sessionToken = Environment.GetEnvironmentVariable(EnvVar);
        if (!IsSessionToken(sessionToken)) return;
        if (Interlocked.Exchange(ref _started, 1) == 1) return;

        _pipeName = PipeNamePrefix + sessionToken;
        _inputAllowed = Environment.GetEnvironmentVariable(InputEnvVar) == "1";
        _tokenDigest = Convert.ToHexString(
            System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(sessionToken)))
            .ToLowerInvariant();
        Ghostty.Notifications.ToastObservation.Enable();

        _lifetime = new CancellationTokenSource();
        var token = _lifetime.Token;
        window.Closed += (_, _) =>
        {
            try { _lifetime.Cancel(); } catch (ObjectDisposedException) { }
        };
        Diag("seam starting");
        _ = Task.Run(() => ServeAsync(window, token));
    }

    /// <summary>
    /// Exactly 32 hex characters and nothing else. Exact rather than
    /// "at least", so there is one spelling of an armed seam and no sliding
    /// scale of weak ones; closed alphabet, so the value can be concatenated
    /// into a pipe name without any further sanitising.
    /// </summary>
    private static bool IsSessionToken(string? value)
    {
        if (value is null || value.Length != TokenLength) return false;
        foreach (var c in value)
        {
            if (!char.IsAsciiHexDigit(c)) return false;
        }
        return true;
    }

    /// <summary>
    /// One connection at a time; a client that hangs up (or dies) frees the
    /// name for the next. Transport-level failures are not findings: the
    /// loop keeps serving.
    /// </summary>
    private static async Task ServeAsync(MainWindow window, CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            NamedPipeServerStream pipe;
            try
            {
                // CurrentUserOnly is the ACL. Without it the DACL Windows
                // hands an unsecured pipe grants Everyone and ANONYMOUS LOGON
                // generic read -- measured, not assumed:
                //   D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;FA;;;<user>)(A;;FR;;;WD)(A;;FR;;;AN)
                // Read is not enough to send a command, but it IS enough to
                // take the one server instance and hold it, from another
                // account on the box or from an authenticated SMB peer over
                // \\host\pipe\. With the flag the DACL is a single ACE for
                // this user.
                pipe = new NamedPipeServerStream(
                    _pipeName!, PipeDirection.InOut, maxNumberOfServerInstances: 1,
                    PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                // Something already owns a name derived from this session's
                // token, which is not something that happens by accident.
                // Going quiet is still the right move -- a retry loop would
                // hot-spin on a name it can never take -- and the driver
                // hears about it as a connect that times out.
                return;
            }
            try
            {
                await pipe.WaitForConnectionAsync(token);
                await ServeConnectionAsync(pipe, window, token);
            }
            catch (OperationCanceledException) { Diag("accept loop: cancelled"); break; }
            catch (Exception ex) when (ex is IOException or ObjectDisposedException)
            {
                // The client hung up mid-conversation. Fall through to the
                // finally, then accept the next connection.
                Diag($"connection recycled: {Describe(ex)}");
            }
            catch (Exception ex)
            {
                // Anything else used to escape the accept loop entirely,
                // killing the seam for the rest of the process's life while
                // the client sat on an open pipe that would never answer.
                // Recorded, and the loop keeps accepting - paced, so a
                // persistently recurring fault cannot hot-spin it.
                Diag($"accept loop swallowed: {Describe(ex)}");
                Thread.Sleep(250);
            }
            finally
            {
                try { if (pipe is { IsConnected: true }) pipe.Disconnect(); }
                catch { /* the name must free up either way */ }
                pipe.Dispose();
            }
        }
    }

    private static async Task ServeConnectionAsync(
        NamedPipeServerStream pipe, MainWindow window, CancellationToken token)
    {
        var reader = new BoundedLineReader(pipe, MaxRequestBytes);
        var writer = new StreamWriter(pipe, new UTF8Encoding(false))
        {
            AutoFlush = true,
            NewLine = "\n",
        };
        while (!token.IsCancellationRequested && pipe.IsConnected)
        {
            var (status, line) = await reader.ReadLineAsync(token);
            if (status == LineStatus.Eof)
            {
                Diag("loop exit: client hung up (Eof)");
                return; // client hung up
            }
            if (status == LineStatus.TooLong)
            {
                // There is no resyncing after this: the rest of the oversized
                // line is bytes of unknown shape, and treating whatever
                // follows the cap as the next request is how a length bug
                // becomes a parsing bug. Say so once and drop the connection;
                // the accept loop takes the next client.
                await writer.WriteLineAsync(
                    Error("parse", $"request exceeds {MaxRequestBytes} bytes"));
                Diag("loop exit: oversized request");
                return;
            }
            if (string.IsNullOrWhiteSpace(line)) continue;
            Diag($"read: {line[..Math.Min(60, line.Length)]}");
            string response;
            try
            {
                response = await ExecuteAsync(window, line);
                Diag("responded");
            }
            catch (Exception ex)
            {
                // ExecuteAsync guards its own handlers; what escapes here is
                // infrastructure (the marshal, the settle) and it used to kill
                // the whole session. Answer it and keep serving.
                Diag($"ExecuteAsync escaped: {Describe(ex)}");
                response = Error("seam", Describe(ex));
            }
            try
            {
                await writer.WriteLineAsync(response);
            }
            catch (Exception ex)
            {
                Diag($"response write failed: {Describe(ex)}");
                return;
            }
        }
        Diag($"loop exit: cancelled={token.IsCancellationRequested} connected={pipe.IsConnected}");
    }

    /// <summary>
    /// Side-channel diagnostics for the seam itself: when the environment
    /// names a file, every abnormal path above appends a line to it. The
    /// harnesses drive this pipe blind, so a server that dies silently turns
    /// every downstream read into an unexplained hang; this is how a hang
    /// becomes a named exception instead.
    /// </summary>
    private static void Diag(string what)
    {
        var path = Environment.GetEnvironmentVariable("WINTTY_TEST_SEAM_DIAG");
        if (string.IsNullOrEmpty(path)) return;
        try
        {
            System.IO.File.AppendAllText(path,
                $"{DateTimeOffset.Now:O} {what}{Environment.NewLine}");
        }
        catch { /* diagnostics must never take the seam down */ }
    }

    private enum LineStatus
    {
        /// <summary>A complete line, within the cap.</summary>
        Ok,

        /// <summary>The client hung up.</summary>
        Eof,

        /// <summary>The cap was reached before a newline was.</summary>
        TooLong,
    }

    /// <summary>
    /// Reads newline-delimited UTF-8 requests off the pipe with a hard
    /// ceiling on one line.
    ///
    /// This exists because StreamReader.ReadLineAsync has no ceiling. It
    /// buffers until it sees a newline, so a client that opens the pipe and
    /// streams bytes without one grows the buffer until the app dies -- a
    /// memory exhaustion of the whole terminal, driven from outside it, with
    /// no op ever dispatched and nothing in the JSON layer able to see it
    /// coming. The cap has to sit under the reader, not over it.
    /// </summary>
    private sealed class BoundedLineReader(Stream stream, int maxBytes)
    {
        private readonly byte[] _chunk = new byte[4096];
        private readonly MemoryStream _line = new();
        private int _next;
        private int _filled;

        public async Task<(LineStatus Status, string Line)> ReadLineAsync(
            CancellationToken token)
        {
            _line.SetLength(0);
            while (true)
            {
                if (_next == _filled)
                {
                    _filled = await stream.ReadAsync(_chunk, token);
                    _next = 0;
                    // A read of zero is the hang-up. A partial line before it
                    // is a truncated request, not a request: dropping it is
                    // what keeps half a command from being executed.
                    if (_filled == 0) return (LineStatus.Eof, string.Empty);
                }

                var newline = Array.IndexOf(_chunk, (byte)'\n', _next, _filled - _next);
                var take = (newline >= 0 ? newline : _filled) - _next;
                if (_line.Length + take > maxBytes) return (LineStatus.TooLong, string.Empty);

                _line.Write(_chunk, _next, take);
                _next += take;
                if (newline < 0) continue;

                _next++; // step over the newline itself
                var bytes = _line.GetBuffer().AsSpan(0, (int)_line.Length);
                // Trailing CR, because a driver on Windows may spell the
                // terminator "\r\n" even though the protocol says "\n".
                if (bytes.Length > 0 && bytes[^1] == (byte)'\r') bytes = bytes[..^1];
                return (LineStatus.Ok, Encoding.UTF8.GetString(bytes));
            }
        }
    }

    private static async Task<string> ExecuteAsync(MainWindow window, string line)
    {
        JsonDocument doc;
        try
        {
            doc = JsonDocument.Parse(line);
        }
        catch (JsonException ex)
        {
            return Error("parse", $"request is not JSON: {ex.Message}");
        }

        using (doc)
        {
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("op", out var op)
                || op.ValueKind != JsonValueKind.String)
            {
                return Error("parse", "request needs a string 'op'");
            }

            var opName = op.GetString()!;
            try
            {
                return await RunOnUiThreadAsync(
                    window,
                    opName,
                    () => ExecuteOnUiThreadAsync(window, opName, root),
                    settle: !IsObserver(opName));
            }
            catch (Exception ex)
            {
                // A command that throws IS a finding: the response carries
                // it and the app keeps running.
                return Error(opName, Describe(ex));
            }
        }
    }

    /// <summary>
    /// Ops that only look. They skip the settling layout pass, which for a
    /// command that changed nothing has nothing to settle -- and during a
    /// layout switch is ruinous: the morph ghost's Width and Height are
    /// dependent animations, so every frame already has a layout pass
    /// pending, and forcing a synchronous one per sample dragged the
    /// sampling interval from a few milliseconds to about 300 and stretched
    /// the 340ms switch past 900ms. A filmstrip that changes the motion it
    /// is filming is not evidence.
    /// </summary>
    /// <remarks>
    /// get-state is deliberately NOT here. It settles today and the drag
    /// harnesses read their assertions off it, so the pass is part of its
    /// contract; layout-frame is new and owes no one that.
    /// </remarks>
    private static bool IsObserver(string op) =>
        op is "layout-frame" or "surface-state" or "selected-paint" or "clipboard-grants"
            or "notification-info" or "notification-log" or "notification-control";

    /// <summary>
    /// The one marshal: every command, whatever it touches, runs on the
    /// window's UI thread and the response awaits the work.
    /// </summary>
    private static Task<string> RunOnUiThreadAsync(
        MainWindow window, string op, Func<Task<string>> action,
        bool settle = true)
    {
        var done = new TaskCompletionSource<string>(
            TaskCreationOptions.RunContinuationsAsynchronously);
        if (!window.DispatcherQueue.TryEnqueue(async () =>
            {
                try
                {
                    Diag($"ui-delegate start: {op}");
                    var result = await action();
                    // Settled means settled: layout, not just the manager.
                    if (settle) window.TestSeamSettleLayout();
                    Diag($"ui-delegate done: {op}");
                    done.SetResult(result);
                }
                catch (Exception ex)
                {
                    Diag($"ui-delegate fault: {op}: {Describe(ex)}");
                    done.SetResult(Error(op, Describe(ex)));
                }
            }))
        {
            done.SetResult(Error(op, "dispatcher unavailable"));
        }
        return done.Task;
    }

    private static async Task<string> ExecuteOnUiThreadAsync(
        MainWindow window, string op, JsonElement args)
    {
        var manager = window.TabManager;
        switch (op)
        {
            case "get-state":
                return OkWithState(window, manager, op);

            case "seed-tabs":
            {
                var count = ArgInt(args, "count", -1);
                if (count < 1 || count > 32)
                    return Error(op, "count must be 1..32");
                var titles = ArgStrings(args, "titles");

                // `profile` births the added tabs through a RESOLVED profile
                // snapshot, the way every real new-tab funnel does (a
                // restore's tabs all carry snapshots too). A null snapshot
                // is the cold-start shape: PaneHostingPolicy holds a local
                // pane that runs libghostty's default shell, not any
                // profile's command.
                Ghostty.Core.Profiles.ProfileSnapshot? snapshot = null;
                if (ArgString(args, "profile") is { } profileId)
                {
                    var registry = App.ProfileRegistry;
                    if (registry is null) return Error(op, "no profile registry");
                    var resolved = registry.Resolve(profileId);
                    if (resolved is null) return Error(op, $"no profile '{profileId}'");
                    snapshot = Ghostty.Core.Profiles.ProfileSnapshotStore.From(
                        resolved, registry.Version);
                }

                // Deterministic start: seed means a clean slate, so leftover
                // groups and the pinned prefix from a previous scenario go
                // first -- through the manager's own dissolvers. Then close
                // down to one tab (closing the last would close the window),
                // retitle it, and grow the rest. Real tabs through the
                // manager: NewTab runs the pane factory and spawns real
                // shells, exactly the state a human builds.
                while (manager.Groups.Count > 0)
                    manager.DissolveGroup(manager.Groups[0]);
                foreach (var tab in manager.Tabs.ToArray())
                {
                    if (tab.IsPinned) manager.SetPinned(tab, false);
                }
                while (manager.Tabs.Count > 1)
                {
                    manager.CloseTab(manager.Tabs[^1]);
                    // One teardown per dispatcher pass: a synchronous
                    // four-surface close is denser than any human produces,
                    // and native surface teardown racing the next churn is
                    // exactly the interleaving a seam should not invent.
                    if (manager.Tabs.Count > 1)
                        await WaitForLowPriorityAsync(window.DispatcherQueue);
                }
                for (int i = 0; i < count; i++)
                {
                    var tab = i == 0 ? manager.Tabs[0] : manager.NewTab(snapshot);
                    tab.UserOverrideTitle = i < titles.Count ? titles[i] : $"tab-{i + 1}";
                }
                // The tabs all exist now, but their strip rows are still
                // mid-realization: the state walk below reads XAML
                // properties of the just-created containers, and a read
                // that lands before the layout pass settles can throw a
                // COMException from an unrealized element - answering an
                // op whose work succeeded with a failure, while a
                // get-state moments later reads fine. One low-priority
                // pass, the same settle the close loop above already
                // grants teardown, lets realization finish first.
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return OkWithState(window, manager, op);
            }

            case "pin":
            case "unpin":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                // "via":"router" sends it the way the context menu does --
                // through the router command, which announces the change
                // -- otherwise straight through the manager op the drag
                // engine commits through.
                var viaRouter = ArgString(args, "via") == "router";
                if (viaRouter) window.TestSeamRouter.RequestPin(tab, op == "pin");
                else manager.SetPinned(tab, op == "pin");
                return OkWithState(window, manager, op);
            }

            case "group":
            {
                var indices = ArgInts(args, "indices");
                if (indices.Count == 0) return Error(op, "group needs indices");
                var members = new List<TabModel>();
                foreach (var index in indices)
                {
                    var tab = TabAt(manager, index);
                    if (tab is null) return Error(op, $"no tab at index {index}");
                    members.Add(tab);
                }
                // The manager's own ops: one fresh group, then the joins.
                // Refusals (pinned, unowned) come back from the manager as
                // a null group, never as broken state.
                var group = manager.CreateGroup(members[0]);
                if (group is null)
                    return Error(op, "the manager refused the group (pinned or unowned)");
                group.Title = $"group-{manager.Groups.Count}";
                for (int i = 1; i < members.Count; i++)
                    manager.JoinGroup(members[i], group);
                return OkWithState(window, manager, op);
            }

            case "collapse":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                if (tab.Group is null) return Error(op, $"tab {index} is not in a group");
                var collapsed = ArgBool(args, "collapsed", true);
                // "via":"router" sends it the way the header's chevron does:
                // the router's collapse command stages through the strip
                // (focus re-home, drag stand-down) before the manager flips
                // the bit. The default is the bare manager op.
                if (ArgString(args, "via") == "router")
                    window.TestSeamRouter.RequestCollapseGroup(tab.Group, collapsed);
                else
                    manager.CollapseGroup(tab.Group, collapsed);
                return OkWithState(window, manager, op);
            }

            case "layout-frame":
                // One filmstrip frame's worth of truth, and the reason the
                // op exists at all: manager state is identical across a
                // switch that flashes and one that does not, so a frame has
                // to carry what the strips were HOLDING.
                return LayoutFrameJson(window, manager);

            case "toggle-layout":
            {
                // The keyboard path's own dispatch: the router event the
                // chord raises, so the seam cannot drift from the real
                // action.
                window.TestSeamRouter.RequestToggleTabLayout();

                // "await":false answers the moment the switch is under way,
                // leaving the driver free to film it. The pipe serves one
                // command at a time, so a blocking toggle would hold the
                // only channel a sampler could use for the whole flight --
                // the transition would be unobservable through the seam
                // that started it.
                if (!ArgBool(args, "await", true))
                    return OkWithState(window, manager, op);

                // The ack waits out the morph. ToggleTabLayout no-ops while
                // LayoutCoordinator is mid-switch, so a driver that did not
                // wait would silently skip every other toggle.
                var deadline = Environment.TickCount64 + 10_000;
                while (window.TestSeamLayoutSwitching
                       && Environment.TickCount64 < deadline)
                {
                    await Task.Delay(15);
                }
                return window.TestSeamLayoutSwitching
                    ? Error(op, "layout switch did not settle within 10s")
                    : OkWithState(window, manager, op);
            }

            case "toggle-sidebar":
            {
                // The pane-pinned toggle's own dispatch. The ack waits out
                // the width tween by watching the strip's pane width stop
                // moving, so a screenshot taken after this answer shows the
                // settled width.
                var before = window.TestSeamVerticalStrip?.TestSeamPaneWidth ?? -1;
                window.TestSeamRouter.RequestToggleSidebarCollapse();
                var deadline = Environment.TickCount64 + 5_000;
                double stable = before;
                var stableSince = Environment.TickCount64;
                while (Environment.TickCount64 < deadline)
                {
                    await Task.Delay(30);
                    var now = window.TestSeamVerticalStrip?.TestSeamPaneWidth ?? -1;
                    if (now != stable)
                    {
                        stable = now;
                        stableSince = Environment.TickCount64;
                    }
                    else if (Environment.TickCount64 - stableSince > 250)
                    {
                        break;
                    }
                }
                window.TestSeamSettleLayout();
                return OkWithState(window, manager, op);
            }

            case "cycle":
            {
                // The Ctrl+Tab chord's own dispatch, so the switcher popup
                // a driver measures is the one the chord raises. The popup
                // auto-dismisses on a 1.2s timer the moment it opens, so
                // the ack deliberately does not wait for anything beyond
                // the layout settle: a driver that slept here would be
                // photographing an empty window.
                window.TestSeamRouter.RequestMruCycle(ArgBool(args, "forward", true));
                return OkWithState(window, manager, op);
            }

            case "select":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                // The manager's own activation: the same op every click and
                // jump chord funnels into, so the selection sync runs.
                manager.Activate(tab);
                // The window's focus restore rides the dispatcher, so the
                // ack waits that turn out -- otherwise the state below
                // reports the active leaf from before the switch settled.
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return OkWithState(window, manager, op);
            }

            case "close":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                if (manager.Tabs.Count <= 1)
                    return Error(op, "the last tab's close is a window close, which is a "
                        + "different teardown and is not staged here");
                // A multi-pane tab's close asks the user first, through a dialog
                // this assembly can raise but a harness cannot answer. Refused
                // rather than forced, so the op never means something a click
                // does not.
                if (tab.PaneHost.PaneCount > 1)
                    return Error(op, "close refuses a multi-pane tab: a click there "
                        + "raises the confirmation dialog, and answering it is not "
                        + "something this seam stages");
                // The manager's own close -- what the close button reaches once
                // TabCloseConfirmation's single-pane path has skipped the prompt.
                manager.CloseTab(tab);
                // Both strips re-place the selection on the dispatcher, so the
                // ack waits that turn out. Read before it, the state still
                // describes the slot the fill was painted on.
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return OkWithState(window, manager, op);
            }

            case "drag":
            case "drag-paced":
            case "drag-zone":
            case "drag-header":
            case "drag-join":
            {
                var strip = window.TestSeamVerticalStrip;
                if (strip is null)
                    return Error(op, "the vertical strip is not the active host");
                var outcome = op switch
                {
                    // The paced walk films: fine steps on a wall clock so a
                    // capture harness has frames between the moves.
                    "drag-paced" => await strip.TestSeamDragPacedAsync(
                        ArgInt(args, "from", -1), ArgInt(args, "to", -1),
                        ArgInt(args, "tickMs", 45)),
                    // Both halves of the release-classified pin contract.
                    "drag-zone" => await strip.TestSeamDragZoneAsync(
                        ArgInt(args, "from", -1), ArgString(args, "release") == "in"),
                    // The drop on a group header; the product's own drop
                    // grammar decides what the landing means.
                    "drag-header" => await strip.TestSeamDragToHeaderAsync(
                        ArgInt(args, "from", -1), ArgString(args, "group") ?? ""),
                    // Both outcomes of the hold-with-a-ring join: hold
                    // fills the ring and the release groups the pair,
                    // hold=false is the quick release that still sorts.
                    // The dwell's clock is the seam's for the length of
                    // the gesture, so neither outcome is a race.
                    "drag-join" => await strip.TestSeamDragJoinAsync(
                        ArgInt(args, "from", -1), ArgInt(args, "to", -1),
                        ArgBool(args, "hold", true)),
                    _ => await strip.TestSeamDragAsync(
                        ArgInt(args, "from", -1), ArgInt(args, "to", -1)),
                };
                return DragJson(op, outcome);
            }

            case "split":
            {
                // The chord's own dispatch, so a seam split cannot drift
                // from the real action: the same routing entry and the same
                // orientation mapping. The new leaf becomes the active one,
                // exactly as it does for a user.
                var horizontal = ArgString(args, "orientation") == "horizontal";
                var host = window.TestSeamActivePaneHost;
                // An explicit target (leaf=N) names WHICH pane to divide.
                // The index is resolved against the live tree HERE, and
                // that leaf is what the split divides -- never the active
                // slot. Trusting the active slot is the race: a focus write
                // landing between the driver's last drained turn and the
                // splice (the previous split's own focus restoration, a
                // daemon attach completing, a creation-time AutoFocus)
                // moved the split to another pane while the ack reported a
                // newborn found by reference and still read plausible.
                var target = ArgInt(args, "leaf", -1);
                var leavesBefore = host.TestSeamLeaves;
                var targetLeaf = Ghostty.Core.Panes.PaneTree.LeafAt(leavesBefore, target);
                // A negative target is "no leaf named" -- the chord's own
                // untargeted form -- not a bad index. Only an index the
                // driver actually wrote is bounds-checked.
                if (target >= 0 && targetLeaf is null)
                    return Error(op, $"the active tab has no leaf at index {target}");
                var action = horizontal
                    ? Ghostty.Core.Input.PaneAction.SplitHorizontal
                    : Ghostty.Core.Input.PaneAction.SplitVertical;
                if (targetLeaf is null)
                    window.TestSeamRouter.Invoke(action);
                else
                    window.TestSeamRouter.Split(action, targetLeaf);
                // Which leaf this split divided, read off the tree the
                // dispatch left behind: the newborn's sibling, by
                // reference. Never an index taken before the dispatch --
                // that is the request echoed back for the targeted form,
                // and for either form it names a leaf that moved whenever
                // the settle at the head of the split completed a soft
                // close (removing one leaf and shifting every index after
                // it by one).
                var leavesAfter = host.TestSeamLeaves;
                var newborn = leavesAfter.FirstOrDefault(
                    l => !leavesBefore.Contains(l));
                if (newborn is null)
                    return Error(op, "the split added no leaf");
                var divided = Ghostty.Core.Panes.PaneTree.DividedLeafOf(host.RootNode, newborn);
                if (divided is null)
                    return Error(op, "the split added a leaf but divided no leaf");
                var splitAt = leavesAfter.IndexOf(divided);
                // Split defers its focus and the border reposition by a
                // dispatcher turn (the new leaf has no measured size yet),
                // so the ack owes the driver that turn.
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                // That turn lets the deferred focus RUN, not SURVIVE: the
                // splice removed the previously focused terminal, and the
                // focus restoration that follows can hand ActiveLeaf to an
                // older pane after the newborn's turn already ran. So the
                // ack holds the newborn -- found by reference above --
                // re-asserted bounded, and says so honestly if it will not
                // stick instead of acking a lie.
                if (!await HoldActiveAsync(host, newborn, window.DispatcherQueue))
                    return Error(op,
                        "the split's new pane did not hold focus across drained turns");
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("splitAt", splitAt);
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "focus-pane":
            {
                var index = ArgInt(args, "index", -1);
                var host = window.TestSeamActivePaneHost;
                var leaves = host.TestSeamLeaves;
                if (index < 0 || index >= leaves.Count
                    || !leaves[index].Terminal().Focus(
                        Microsoft.UI.Xaml.FocusState.Keyboard))
                    return Error(op, $"the active tab has no leaf at index {index}");
                // Focus lands through GotFocus, and the border follows on
                // the next layout pass; the ack holds the target across
                // drained turns the same way the split ack does, because
                // the same queued-steal window applies to it.
                if (!await HoldActiveAsync(host, leaves[index], window.DispatcherQueue))
                    return Error(op,
                        "the pane did not hold focus across drained turns");
                return OkWithState(window, manager, op);
            }

            case "element-rects":
            {
                // The strip's arranged geometry, so a chrome oracle asserts
                // rects instead of sampling pixels through Mica.
                var strip = window.TestSeamVerticalStrip;
                if (strip is null)
                    return Error(op, "the vertical strip is not the active host");
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    strip.TestSeamWriteElementRects(json);
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "switcher-cells":
            {
                // The cycle popup's card, slot by slot: what each one
                // renders, which group field it sits in and which end of
                // that field it carries, whether it is the selection, and
                // the rects to sample. A UIA client sees only the tile
                // titles -- the field, the header band and the preview body
                // are bare panels with no automation peer -- so an oracle
                // for the group grammar or for "which tile is lit" has to
                // come through here. Read while the popup is up: it
                // dismisses itself on a 1.2s timer.
                //
                // ONE refusal, and it is the popup's absence. The predecessor
                // op refused a second time when the client-to-screen
                // conversion failed, because it had a single rect to report
                // and no way to report half of it. This one has a rect per
                // slot per surface, so a conversion that fails writes a null
                // into that slot and the rest of the card still arrives: a
                // harness reading a null there knows the popup was up and
                // that one rect could not be placed, which is the same
                // distinction the second refusal carried and is now carried
                // per-rect instead of for the whole reply.
                if (!window.TestSeamSwitcherOpen)
                    return Error(op, "no switcher: the cycle popup is not up");
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    window.TestSeamWriteSwitcherCells(json);
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "surface-refresh":
            {
                // Probe: ask libghostty to schedule a fresh frame for the
                // tab's active pane. A capture harness uses it to separate
                // "the cells hold the text but no frame presented it"
                // (refresh revives the text) from "the cells never got the
                // text" (refresh changes nothing). Read-only.
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var handle = tab.PaneHost.ActiveLeaf.Terminal().SurfaceHandle;
                if (handle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                Interop.NativeMethods.SurfaceRefresh(new Interop.GhosttySurface(handle));
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteEndObject();
                });
            }
            case "screen-text":
            {
                // Read-only: a leaf's viewport as libghostty sees it,
                // flattened from the cell grid, with the cursor's grid
                // position. leaf=-1 reads the active leaf. A capture
                // harness pairs this with pixels to separate "the buffer
                // never got the text" (this is missing) from "the buffer
                // has it and the frame does not" (this is present).
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var host = (Panes.PaneHost)tab.PaneHost;
                var terminal = host.TestSeamLeafTerminal(
                    ArgInt(args, "leaf", -1))
                    ?? host.ActiveLeaf.Terminal();
                if (terminal.SurfaceHandle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                var grid = Interop.NativeMethods.SurfaceReadCells(
                    new Interop.GhosttySurface(terminal.SurfaceHandle));
                if (grid is null)
                    return Error(op, $"tab {index} cell read failed");
                var g = grid.Value;
                var text = CellsToViewportText(g);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("index", index);
                    json.WriteNumber("leaf",
                        ArgInt(args, "leaf", -1));
                    json.WriteNumber("rows", g.Rows);
                    json.WriteNumber("cols", g.Cols);
                    json.WriteNumber("cursorRow", g.CursorRow);
                    json.WriteNumber("cursorCol", g.CursorCol);
                    json.WriteBoolean("cursorInViewport", g.CursorInViewport);
                    json.WriteString("text", text);
                    json.WriteEndObject();
                });
            }

            case "screen-history":
            {
                // Read-only: the PRIMARY screen's row counts from the app's own
                // page list. Read by key, never the active screen, so an
                // alternate-screen excursion is measured against primary history
                // (which never retains scrollback). Omitted index = active tab,
                // matching send-text; callers may pass an explicit tab index.
                var index = ArgInt(args, "index", manager.IndexOf(manager.ActiveTab));
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var host = (Panes.PaneHost)tab.PaneHost;
                var terminal = host.TestSeamLeafTerminal(
                    ArgInt(args, "leaf", -1))
                    ?? host.ActiveLeaf.Terminal();
                if (terminal.SurfaceHandle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                var history = Interop.NativeMethods.SurfaceReadHistory(
                    new Interop.GhosttySurface(terminal.SurfaceHandle));
                if (history is null)
                    return Error(op, $"tab {index} history read failed");
                var h = history.Value;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("index", index);
                    json.WriteNumber("leaf", ArgInt(args, "leaf", -1));
                    json.WriteNumber("totalLines", h.TotalLines);
                    json.WriteNumber("screenLines", h.ScreenLines);
                    json.WriteEndObject();
                });
            }

            case "clipboard-answer":
            {
                // Arms ONE grant that answers the next OSC 52 clipboard-read prompt from the
                // named tab/leaf with Allow (never remember), so an unattended run can observe
                // the reply a person would have allowed. A grant decides a security prompt, so
                // it sits behind the input opt-in like the other ops that act on a live shell.
                // It is scoped to that surface and lapses after a minute: a read from another
                // pane, or one arriving once the harness has moved on, is prompted as usual. The
                // grant never touches the configured default.
                if (!_inputAllowed)
                    return Error(op, $"clipboard-answer is off; set {InputEnvVar}=1 to arm it");
                var index = ArgInt(args, "index", manager.IndexOf(manager.ActiveTab));
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var host = (Panes.PaneHost)tab.PaneHost;
                var terminal = host.TestSeamLeafTerminal(ArgInt(args, "leaf", -1))
                    ?? host.ActiveLeaf.Terminal();
                if (terminal.SurfaceHandle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                Ghostty.Core.Clipboard.SeamClipboardGrant.Current.Arm(
                    terminal.SurfaceHandle, TimeSpan.FromSeconds(60));
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("pending", Ghostty.Core.Clipboard.SeamClipboardGrant.Current.IsArmed ? 1 : 0);
                    json.WriteEndObject();
                });
            }

            case "clipboard-grants":
            {
                // Read-only: how many prompts the seam grant has answered and whether one is
                // still waiting. The collector cites the grant a reading ran under.
                var grant = Ghostty.Core.Clipboard.SeamClipboardGrant.Current;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("grants", grant.Grants);
                    json.WriteNumber("pending", grant.IsArmed ? 1 : 0);
                    json.WriteEndObject();
                });
            }

            case "notification-info":
            {
                // Read-only channel identity: the collector compares this digest with the token its
                // inherited terminal environment carries, so two different seam channels cannot be
                // mistaken for the same notification observer.
                if (!Ghostty.Notifications.ToastObservation.Enabled)
                    return Error(op, "the notification observer is not enabled");
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteString("tokenDigest", _tokenDigest ?? "");
                    json.WriteEndObject();
                });
            }

            case "notification-log":
            {
                // Read-only: every toast attempt after `afterId`, split into accepted deliveries and
                // failed attempts, so the collector's fixture can decide the row from app evidence.
                if (!Ghostty.Notifications.ToastObservation.Enabled)
                    return Error(op, "the notification observer is not enabled");
                var afterId = ArgInt(args, "afterId", 0);
                if (afterId < 0) return Error(op, "afterId must be non-negative");
                var snapshot = Ghostty.Notifications.ToastObservation.Read(afterId);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("lastId", snapshot.LastId);
                    json.WriteStartArray("entries");
                    foreach (var entry in snapshot.Entries)
                    {
                        json.WriteStartObject();
                        json.WriteNumber("id", entry.Id);
                        json.WriteString("title", entry.Title);
                        json.WriteString("body", entry.Body);
                        json.WriteString("surfaceKey", entry.SurfaceKey);
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    json.WriteStartArray("problems");
                    foreach (var problem in snapshot.Problems)
                    {
                        json.WriteStartObject();
                        json.WriteNumber("id", problem.Id);
                        json.WriteString("reason", problem.Reason);
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    json.WriteEndObject();
                });
            }

            case "notification-control":
            {
                // Sends a control notification through the app's real WinAppSDK toast sink, so the
                // observer is proven able to see the same path the target OSC takes. Outward effect,
                // so behind the input opt-in like the other mutating seam ops.
                if (!_inputAllowed)
                    return Error(op, $"notification-control is off; set {InputEnvVar}=1 to arm it");
                var title = ArgString(args, "title") ?? "";
                var body = ArgString(args, "body");
                if (string.IsNullOrEmpty(body))
                    return Error(op, "notification-control needs a non-empty body");
                var surfaceKey = ArgString(args, "surfaceKey") ?? "";
                var before = Ghostty.Notifications.ToastObservation.Read(0).LastId;
                var notifier = new Ghostty.Notifications.AppNotificationToastNotifier(
                    Microsoft.Extensions.Logging.Abstractions.NullLogger<Ghostty.Notifications.AppNotificationToastNotifier>.Instance);
                notifier.Show(new Ghostty.Core.Notifications.ToastRequest(title, body, surfaceKey));
                var after = Ghostty.Notifications.ToastObservation.Read(before);
                if (after.Entries.Count == 0 || after.Problems.Count > 0)
                {
                    var reason = after.Problems.Count > 0
                        ? after.Problems[after.Problems.Count - 1].Reason
                        : "the toast sink recorded no accepted notification";
                    return Error(op, reason);
                }
                var id = after.Entries[after.Entries.Count - 1].Id;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("id", id);
                    json.WriteEndObject();
                });
            }

            case "screen-scroll":
            {
                // Scrolls one leaf's viewport through the real
                // binding-action path (no key input) and returns the viewport
                // text. `row` is optional; -1 reads the current viewport
                // without scrolling, and a row past the end clamps to the
                // active viewport (the bottom). `scroll_to_row:N` is
                // synchronous (`scroll_to_bottom` queues to the IO thread and
                // would race the read).
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var host = (Panes.PaneHost)tab.PaneHost;
                var terminal = host.TestSeamLeafTerminal(
                    ArgInt(args, "leaf", -1))
                    ?? host.ActiveLeaf.Terminal();
                if (terminal.SurfaceHandle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                var handle = new Interop.GhosttySurface(terminal.SurfaceHandle);
                var row = ArgInt(args, "row", -1);
                if (row >= 0)
                {
                    var action = $"scroll_to_row:{row}";
                    var actionBytes = Encoding.UTF8.GetBytes(action);
                    bool applied;
                    unsafe
                    {
                        fixed (byte* p = actionBytes)
                        {
                            applied = Interop.NativeMethods.SurfaceBindingAction(
                                handle, p, (UIntPtr)actionBytes.Length);
                        }
                    }
                    if (!applied)
                        return Error(op, $"binding action '{action}' refused");
                }
                var grid = Interop.NativeMethods.SurfaceReadCells(handle);
                if (grid is null)
                    return Error(op, $"tab {index} cell read failed");
                var g = grid.Value;
                var text = CellsToViewportText(g);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("index", index);
                    json.WriteNumber("leaf", ArgInt(args, "leaf", -1));
                    json.WriteNumber("row", row);
                    json.WriteNumber("rows", g.Rows);
                    json.WriteNumber("cols", g.Cols);
                    json.WriteNumber("cursorRow", g.CursorRow);
                    json.WriteNumber("cursorCol", g.CursorCol);
                    json.WriteBoolean("cursorInViewport", g.CursorInViewport);
                    json.WriteString("text", text);
                    json.WriteEndObject();
                });
            }

            case "send-text":
            {
                // The one op that is not "drive the UI". Bytes handed to a
                // live shell are commands run as the user, so this is a
                // different power from every other op here and carries its
                // own opt-in. A harness that drags tabs does not set it, and
                // therefore cannot be turned into a shell by whatever reaches
                // the pipe.
                if (!_inputAllowed)
                    return Error(op, $"send-text is off; set {InputEnvVar}=1 to arm it");
                var text = ArgString(args, "text");
                if (string.IsNullOrEmpty(text)) return Error(op, "send-text needs text");
                var index = ArgInt(args, "index", manager.IndexOf(manager.ActiveTab));
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                // The shell's own input path: one ghostty_surface_text on the
                // pane the tab is focused on. "\n" is spelled out by the
                // driver as "\r" -- a submitted line is the caller's decision,
                // not this op's.
                if (!tab.PaneHost.ActiveLeaf.Terminal().TestSeamSendText(text))
                    return Error(op, $"tab {index} has no live surface");
                return OkWithState(window, manager, op);
            }

            case "ui-liveness":
            {
                // The all-panes liveness walk: every LIVE pane in the active
                // tab answers for itself -- visible through its whole
                // ancestor chain, effectively opaque (an ancestor left at
                // partial opacity fails the pane, not just the pane's own
                // property), non-zero sized, hit-testable over its own slot,
                // and echoing typed input back through the shell's real
                // in-process path. The defect class is a pane that sits
                // empty and unresponsive while everything around it passes:
                // a pane whose surface never came up answers no echo and no
                // hit over its own slot, so the walk reds exactly there.
                // The echo types markers into live shells, so the whole op
                // sits behind send-text's own opt-in: a harness that only
                // moves chrome must not be able to make a shell type.
                if (!_inputAllowed)
                    return Error(op, $"ui-liveness is off; set {InputEnvVar}=1 to arm it (its echo types into live shells)");
                if (manager.ActiveTab is null)
                    return Error(op, "no active tab");
                var host = (Panes.PaneHost)manager.ActiveTab.PaneHost;
                var leaves = host.TestSeamLeaves;
                // A walk over zero panes would read as "every pane answered
                // every arm" to a judge that only checks failure fields, so
                // a dead tree or a torn-down tab refuses instead of
                // answering green.
                if (leaves.Count == 0)
                    return Error(op, "no live panes to walk: the liveness answer refuses a vacuous walk");

                // The deliberate defect, when asked for: the topmost visual
                // ancestor below the window, at a partial opacity for THIS
                // walk only -- the shape a leaked fade or a half-applied
                // cover leaves behind, applied where the composite arm
                // exists to catch it. Restored in the finally below, so a
                // walk that threw still puts the ancestor back.
                double? seeded = null;
                Microsoft.UI.Xaml.FrameworkElement? defectTarget = null;
                var defectBefore = 1.0;
                if (args.TryGetProperty("seedAncestorOpacity", out var seedEl))
                {
                    // Strict parse: a misspelled seed that silently walked
                    // clean would be indistinguishable from an unseeded one.
                    if (seedEl.ValueKind != JsonValueKind.Number
                        || !seedEl.TryGetDouble(out var seed)
                        || seed < 0.0 || seed > 1.0
                        || Math.Abs(seed - 1.0) <= 0.001)
                    {
                        return Error(op,
                            "seedAncestorOpacity needs a number in [0,1] below 1; 1 is the unseeded walk");
                    }

                    var seedWalk = (Microsoft.UI.Xaml.DependencyObject)leaves[0].Terminal();
                    while (Microsoft.UI.Xaml.Media.VisualTreeHelper
                            .GetParent(seedWalk) is { } parent)
                    {
                        if (parent is Microsoft.UI.Xaml.FrameworkElement parentFe)
                        {
                            defectTarget = parentFe;
                        }

                        seedWalk = parent;
                    }

                    if (defectTarget is null)
                    {
                        return Error(op,
                            "cannot seed the ancestor-opacity defect: the pane has no ancestor below the window");
                    }

                    defectBefore = defectTarget.Opacity;
                    defectTarget.Opacity = seed;
                    seeded = seed;
                }

                try
                {
                    return await UiLivenessJsonAsync(window, op, host, leaves, seeded);
                }
                finally
                {
                    if (defectTarget is not null)
                    {
                        defectTarget.Opacity = defectBefore;
                    }
                }
            }

            case "tab-labels":
            {
                // What the shell reported and what the strip drew, per tab.
                // The cwd side proves the OSC 7 / OSC 9;9 round trip reached
                // the app; the rendered side proves the label followed.
                //
                // Two cwds, not one, and the pair is the point (#1290). `cwd`
                // is the PANE's own answer (the active leaf's LastCwd, which
                // session restore spawns into); `tabCwd` is the TAB's, the
                // copy the strips compose their label from and the tab-level
                // session state reads. They are separate stores bridged by
                // IPaneHost.CwdChanged, so a bridge that drops leaves the
                // pane right and the tab on the previous directory -- and
                // until this field existed the harness could not see that
                // disagreement, only its consequence in the rendered text.
                var strip = window.TestSeamVerticalStrip;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteStartArray("labels");
                    for (int i = 0; i < manager.Tabs.Count; i++)
                    {
                        var tab = manager.Tabs[i];
                        json.WriteStartObject();
                        json.WriteNumber("index", i);
                        json.WriteString("title", tab.EffectiveTitle);
                        json.WriteString("tooltip", tab.TooltipText);
                        if (tab.HoverText is { } hover) json.WriteString("hover", hover);
                        else json.WriteNull("hover");
                        json.WriteBoolean("settling", tab.IsSettling);
                        json.WriteBoolean("home", tab.IsHome);
                        json.WriteString("iconTooltip", tab.TabIcon.TooltipText);
                        json.WriteString("profile", tab.ProfileSnapshot?.DisplayName ?? "");
                        if (tab.PaneHost.ActiveLeaf.LastCwd is { } cwd)
                            json.WriteString("cwd", cwd);
                        if (tab.ShellReportedCwd is { } tabCwd)
                            json.WriteString("tabCwd", tabCwd);
                        if (tab.ShellReportedTitle is { } shell)
                            json.WriteString("shellTitle", shell);
                        json.WriteString("iconKey", IconKey(tab.TabIcon.Icon));
                        if (strip?.TestSeamRenderedRow(tab) is { } row)
                        {
                            json.WriteString("rendered", row.Title);
                            if (row.Tooltip is { } tip) json.WriteString("renderedTooltip", tip);
                            else json.WriteNull("renderedTooltip");
                            json.WriteString("renderedIcon", RenderedIcon(row.Icon));
                            json.WriteBoolean("renderedHomeGlyph", row.HomeGlyph);
                        }
                        // The other layout's surface, present only while the
                        // horizontal strip is the one on screen: the header
                        // TextBlock and the TabViewItem's own tooltip.
                        if (window.TestSeamTabHost?.TestSeamRenderedItem(tab) is { } item)
                        {
                            json.WriteString("renderedH", item.Title);
                            if (item.Tooltip is { } tipH) json.WriteString("renderedTooltipH", tipH);
                            else json.WriteNull("renderedTooltipH");
                            json.WriteBoolean("renderedHomeGlyphH", item.HomeGlyph);
                        }
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    json.WriteEndObject();
                });
            }

            case "tab-status":
            {
                // What a program status report put on each tab, and what
                // the strip is drawing for it: the model value, and the
                // glyph and word taken from the live element rather than
                // recomputed, so a refresh that never reached the row is
                // visible here.
                var strip = window.TestSeamVerticalStrip;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("claimed", TabModel.ProgramStatusPresentationClaimed);
                    json.WriteStartArray("tabs");
                    for (int i = 0; i < manager.Tabs.Count; i++)
                    {
                        var tab = manager.Tabs[i];
                        json.WriteStartObject();
                        json.WriteNumber("index", i);
                        json.WriteString("title", tab.EffectiveTitle);
                        json.WriteString("status", tab.ProgramStatus.ToString());
                        json.WriteBoolean("visible", Ghostty.Tabs.TabProgramStatusChrome.Visible(tab));
                        json.WriteString("automation", Ghostty.Tabs.TabProgramStatusChrome.AutomationLabel(tab.ProgramStatus));
                        json.WriteString("itemStatus", TabAccessibleText.Status(tab));
                        json.WriteString("tooltip", tab.TooltipText);
                        if (tab.HoverText is { } hover) json.WriteString("hover", hover);
                        else json.WriteNull("hover");
                        var drawn = strip?.TestSeamRenderedStatus(tab)
                                    ?? strip?.TestSeamPinnedStatus(tab)
                                    ?? window.TestSeamTabHost?.TestSeamRenderedStatusH(tab);
                        if (drawn is { } d)
                        {
                            json.WriteString("renderedGlyph", d.Glyph);
                            json.WriteBoolean("renderedShown", d.Shown);
                            json.WriteString("renderedName", d.Name);
                        }
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    json.WriteEndObject();
                });
            }

            case "probe":
                // Reads only: where focus sits and how many KeyDown events
                // the window content has seen. The one op that answers
                // "did the framework deliver that key?" for a press this
                // seam did not itself make.
                return OkWithFocus(window, manager, op, window.TestSeamFocusLocation, null);

            case "focus":
            {
                // Real focus, set the way a click sets it. "frame" lands on
                // the first focusable element of the active tab host (a tab
                // row); "tab-row" lands on the active tab's row ITSELF,
                // which the first-focusable walk only sometimes reaches;
                // "pane" on the active leaf's terminal.
                var target = ArgString(args, "target");
                var moved = target switch
                {
                    "frame" => window.TestSeamFocusFrame(),
                    "tab-row" => window.TestSeamFocusTabRow(),
                    "pane" => window.TestSeamFocusPane(),
                    _ => false,
                };
                return moved
                    ? OkWithFocus(window, manager, op, window.TestSeamFocusLocation, null)
                    : Error(op, $"focus is '{window.TestSeamFocusLocation}', not '{target}'");
            }

            case "chord":
            {
                var key = ArgInt(args, "key", -1);
                if (key is < 0 or > 0xFF)
                    return Error(op, "key must be a virtual-key code 0..255");
                var mods = Windows.System.VirtualKeyModifiers.None;
                if (ArgBool(args, "ctrl", false))
                    mods |= Windows.System.VirtualKeyModifiers.Control;
                if (ArgBool(args, "shift", false))
                    mods |= Windows.System.VirtualKeyModifiers.Shift;
                if (ArgBool(args, "alt", false))
                    mods |= Windows.System.VirtualKeyModifiers.Menu;
                if (ArgBool(args, "win", false))
                    mods |= Windows.System.VirtualKeyModifiers.Windows;

                // Read focus BEFORE dispatching: the answer must name where
                // the router made its decision, and several actions re-home
                // focus into a pane on their way (a layout switch, a new
                // tab), which would otherwise erase the very thing the
                // scenario is asserting about.
                var focus = window.TestSeamFocusLocation;

                // The window's real routing function -- focus gate, residual
                // table, libghostty match, dispatch -- one call below the
                // framework. Modifiers are passed because no key is actually
                // held; everything else is the shipped path.
                var dispatched = window.TestSeamFrameChord(key, mods);

                // A libghostty-matched chord lands as an apprt action the
                // host re-posts to this thread, so the tab op it performs
                // runs a tick later than the call above returns.
                await WaitForLowPriorityAsync(window.DispatcherQueue);

                // A layout toggle animates, so the ack waits it out and the
                // state this answers with is the settled one.
                var deadline = Environment.TickCount64 + 10_000;
                while (window.TestSeamLayoutSwitching
                       && Environment.TickCount64 < deadline)
                {
                    await Task.Delay(15);
                }
                return OkWithFocus(window, manager, op, focus, dispatched);
            }

            case "tab-color":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var name = ArgString(args, "color") ?? "None";
                if (ParseTabColor(name) is not { } color)
                    return Error(op, $"unknown colour '{name}'");
                // The context menu's own assignment (TabContextMenuBuilder's
                // colour picker is `tab.Color = color`), so the seam drives
                // the INPC chain the product drives and cannot repaint
                // anything the menu would leave alone.
                tab.Color = color;
                return OkWithState(window, manager, op);
            }

            case "tab-idle":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                // Writes the property the idle tracker's sweep owns, so a
                // harness can verify every strip's reaction to the idle
                // state (moon glyph + dim, both orientations, pinned and
                // body rows) without waiting out the one-minute
                // threshold. The next sweep overwrites this with the
                // computed truth -- the honest race a scenario must
                // finish inside.
                tab.IsIdle = ArgBool(args, "idle", true);
                return OkWithState(window, manager, op);
            }

            case "surface-mem":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var handle = tab.PaneHost.ActiveLeaf.Terminal().SurfaceHandle;
                if (handle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                var s = Interop.NativeMethods.GetSurfaceMemoryStats(
                    new Interop.GhosttySurface(handle));
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("totalPages", s.TotalPages);
                    json.WriteNumber("compressedPages", s.CompressedPages);
                    json.WriteNumber("residentRawBytes", s.ResidentRawBytes);
                    json.WriteNumber("decommittedRawBytes", s.DecommittedRawBytes);
                    json.WriteNumber("encodedBytes", s.EncodedBytes);
                    json.WriteNumber("activitySerial", s.ActivitySerial);
                    json.WriteEndObject();
                });
            }

            case "profiles":
            {
                // Read-only: the registry's resolved visible set, so a
                // driver can sweep every profile this machine has rather
                // than hardcode ids out of band. Discovery composes
                // asynchronously at startup, so a driver that needs the
                // full set polls until two answers agree. Hidden profiles
                // are deliberately absent: they are not openable from the
                // UI either.
                var registry = App.ProfileRegistry;
                if (registry is null) return Error(op, "no profile registry");
                var profiles = registry.Profiles;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("count", profiles.Count);
                    if (registry.DefaultProfileId is { } def) json.WriteString("default", def);
                    else json.WriteNull("default");
                    json.WriteStartArray("profiles");
                    foreach (var p in profiles)
                    {
                        json.WriteStartObject();
                        json.WriteString("id", p.Id);
                        json.WriteString("name", p.Name);
                        json.WriteString("command", p.Command);
                        json.WriteBoolean("default", p.IsDefault);
                        json.WriteBoolean("restartsOnExit", p.RestartOnExit);
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    json.WriteEndObject();
                });
            }

            case "open-profile":
            {
                // A new tab on a named profile, through the window's own
                // funnel: the same call the profile slot chords make.
                var id = ArgString(args, "id");
                if (string.IsNullOrEmpty(id)) return Error(op, "id is required");
                // OpenProfile falls back to the default profile for an id it
                // cannot resolve; a driver asking for a named profile must
                // hear that it is not there rather than get a different one.
                if (App.ProfileRegistry?.Resolve(id) is null)
                    return Error(op, $"no profile '{id}'");
                window.OpenProfile(id, Ghostty.Core.Profiles.ProfileLaunchTarget.NewTab);
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return OkWithState(window, manager, op);
            }

            case "surface-size":
            {
                // The size libghostty holds for a tab's active pane (the
                // size its pty was last told) and the size it was created
                // at (the size its pty started with). Read-only. A pane
                // whose surface does not exist yet answers live=false: no
                // pty has been started, which is a state and not an error.
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var terminal = tab.PaneHost.ActiveLeaf.Terminal();
                var handle = terminal.SurfaceHandle;
                var scale = terminal.TestSeamCompositionScale;
                if (handle == IntPtr.Zero)
                {
                    return Json(json =>
                    {
                        json.WriteStartObject();
                        json.WriteBoolean("ok", true);
                        json.WriteString("op", op);
                        json.WriteBoolean("live", false);
                        json.WriteNumber("scale", scale);
                        json.WriteEndObject();
                    });
                }
                var sz = Interop.NativeMethods.SurfaceSize(
                    new Interop.GhosttySurface(handle));
                var spawn = terminal.SpawnSize;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("live", true);
                    json.WriteNumber("scale", scale);
                    json.WriteNumber("cols", sz.Columns);
                    json.WriteNumber("rows", sz.Rows);
                    json.WriteNumber("widthPx", sz.WidthPx);
                    json.WriteNumber("heightPx", sz.HeightPx);
                    json.WriteNumber("cellWidthPx", sz.CellWidthPx);
                    json.WriteNumber("cellHeightPx", sz.CellHeightPx);
                    json.WriteNumber("spawnCols", spawn.Cols);
                    json.WriteNumber("spawnRows", spawn.Rows);
                    json.WriteNumber("spawnWidthPx", spawn.WidthPx);
                    json.WriteNumber("spawnHeightPx", spawn.HeightPx);
                    json.WriteEndObject();
                });
            }

            case "surface-dormant":
            {
                // Tier C dormancy driver: "go" asks the surface's
                // terminal to freeze into its snapshot (fire-and-forget
                // across the IO thread; read back with "check", which a
                // harness polls), "check" only reads the flag. The
                // product trigger is deliberately unwired, so this op
                // is the only driver the dormancy machinery has.
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var handle = tab.PaneHost.ActiveLeaf.Terminal().SurfaceHandle;
                if (handle == IntPtr.Zero)
                    return Error(op, $"tab {index} has no live surface");
                var mode = ArgString(args, "mode") ?? "go";
                var sent = false;
                if (mode == "go")
                    sent = Interop.NativeMethods.SurfaceGoDormant(
                        new Interop.GhosttySurface(handle));
                else if (mode != "check")
                    return Error(op, $"unknown mode '{mode}' (go or check)");
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("sent", sent);
                    json.WriteBoolean("dormant", Interop.NativeMethods.SurfaceIsDormant(
                        new Interop.GhosttySurface(handle)));
                    json.WriteEndObject();
                });
            }

            case "surface-fault":
            {
                // Reproduce the GPU-less startup crash's precondition on
                // healthy hardware: the next N surface creations report
                // what libghostty reports when the renderer device cannot
                // be built (a zero handle), which is the state that used
                // to AV (pin era) or throw out of the layout handler.
                // {"count": N} arms N failures, {"count": 0} disarms.
                // Strict numeric parse: a non-numeric count silently
                // disarming would be indistinguishable from an armed one.
                if (!args.TryGetProperty("count", out var countEl)
                    || countEl.ValueKind != JsonValueKind.Number
                    || !countEl.TryGetInt32(out var count)
                    || count < 0)
                {
                    return Error(op, "surface-fault needs a non-negative integer count (0 disarms)");
                }
                Controls.TerminalControl.TestSeamFaultSurfaceNew = count;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("armed", count);
                    json.WriteEndObject();
                });
            }

            case "surface-state":
            {
                // Readback for the surface-creation retry: what the fault
                // left behind, with no native call on a zero handle.
                // retriesLeft is -1 when no retry is armed; attempted says
                // whether a creation ever ran, so "never attempted"
                // (false/-1) is distinguishable from "gave up" (true/-1).
                // An observer op: polls must not force layout passes, or
                // the polls would share the retry's creation path and a
                // driver could never tell which one recovered the pane.
                // leaf (optional) reads a specific leaf instead of the
                // active one; panelW/panelH report the measured size the
                // creation gate keys on (zero = never measured).
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var stateHost = (Panes.PaneHost)tab.PaneHost;
                var terminal = stateHost.TestSeamLeafTerminal(
                    ArgInt(args, "leaf", -1))
                    ?? tab.PaneHost.ActiveLeaf.Terminal();
                var panelSize = terminal.TestSeamPanelSize;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("index", index);
                    json.WriteBoolean("hasSurface", terminal.TestSeamHasSurface);
                    json.WriteBoolean("attempted", terminal.TestSeamSurfaceAttempted);
                    json.WriteNumber("retriesLeft", terminal.TestSeamSurfaceRetriesLeft);
                    json.WriteNumber("panelW", panelSize.Width);
                    json.WriteNumber("panelH", panelSize.Height);
                    json.WriteEndObject();
                });
            }

            case "selected-paint":
            {
                // Read-only: what each horizontal header's Selected-state
                // parts paint with on the live tree (the fill path and the
                // container stroke), next to the strip's own selection. An
                // observer, so the read cannot re-apply a state and heal
                // what it is asked about.
                var host = window.TestSeamTabHost;
                if (host is null)
                    return Error(op, "the horizontal strip is not the active host");
                var rows = host.TestSeamSelectedPaint();
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteStartArray("headers");
                    foreach (var row in rows)
                    {
                        json.WriteStartObject();
                        json.WriteNumber("index", manager.Tabs.IndexOf(row.Tab));
                        json.WriteBoolean("active", ReferenceEquals(row.Tab, manager.ActiveTab));
                        json.WriteBoolean("selected", row.Selected);
                        json.WriteBoolean("pathShown", row.PathShown);
                        json.WriteBoolean("fillIsField", row.FillIsField);
                        json.WriteString("fill", row.Fill);
                        json.WriteBoolean("borderIsExpected", row.BorderIsExpected);
                        json.WriteString("border", row.Border);
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "header-rect":
            {
                var index = ArgInt(args, "index", -1);
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var host = window.TestSeamTabHost;
                if (host is null)
                    return Error(op, "the horizontal strip is not the active host");
                var part = ArgString(args, "part") ?? "row";
                var local = host.TestSeamHeaderPartRect(tab, part);
                if (local is not { } dip)
                    return Error(op, $"no '{part}' rect for tab {index}");
                var screen = window.TestSeamToScreenPixels(dip, host);
                if (screen is not { } px)
                    return Error(op, $"could not place the '{part}' rect on screen");
                return RectJson(op, part, px, host.TestSeamTagForegroundRgb(tab));
            }

            case "palette-open":
            {
                // The palette chord's own toggle, opening only: a driver that
                // asks for an open palette gets one whether or not it was.
                if (!window.TestSeamPaletteOpen) window.TestSeamTogglePalette();
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return PaletteThemeJson(window, op);
            }

            case "palette-type":
            {
                // A light dismiss can have closed a palette an earlier step
                // opened: re-open one instead of sampling "closed" once,
                // and say so in the readout.
                var paletteRecovered = await EnsurePaletteOpenAsync(window);
                if (!window.TestSeamPaletteOpen) return Error(op, "the palette is not open");
                // Into the search box, so the view model hears it the way it
                // hears typing. perCharMs > 0 types it a character at a time,
                // from what the box already holds when the text extends it,
                // the way a typist's keys land; the theme list's filter then
                // waits for the pause after the last one.
                var text = ArgString(args, "text") ?? "";
                var perChar = Math.Clamp(ArgInt(args, "perCharMs", 0), 0, 1000);
                var ui = window.TestSeamPaletteUI;
                if (perChar == 0)
                {
                    ui.TestSeamType(text);
                }
                else
                {
                    var current = ui.TestSeamSearchText;
                    var from = text.StartsWith(current, StringComparison.Ordinal) ? current.Length : 0;
                    for (var i = from + 1; i <= text.Length; i++)
                    {
                        ui.TestSeamType(text[..i]);
                        if (i < text.Length) await Task.Delay(perChar);
                    }
                }

                // The list the moment the last key landed, read in that same
                // dispatcher turn, before anything else can run: whether a
                // filter is still waiting, how many rows are listed, and how
                // many previews the browse has applied. The answer below
                // comes a turn or more later, by when the wait may be over.
                var vmNow = window.TestSeamPaletteVm;
                var atLastKey = (
                    Pending: vmNow?.IsThemeFilterPending ?? false,
                    Count: vmNow?.FilteredCommands.Count ?? 0,
                    Applies: vmNow?.ThemePreviewApplies ?? 0);

                // thenKey presses a key right after the last character, in
                // the same dispatcher turn, so the filter's wait cannot have
                // ended: Enter pressed before typing pauses.
                if (ArgString(args, "thenKey") is { } thenKey)
                {
                    if (thenKey != "enter") return Error(op, "thenKey must be enter");
                    ui.TestSeamKey(Windows.System.VirtualKey.Enter);
                }

                // settle (the default) waits for the filter and the preview
                // it moves to, so the answer is the settled list; settle=false
                // answers at once, to read the list before the pause ends.
                if (ArgBool(args, "settle", true)
                    && !await WaitForPaletteSettledAsync(window))
                {
                    return Error(op, "the theme filter did not settle within 5s");
                }
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return PaletteThemeJson(window, op, atLastKey, paletteRecovered);
            }

            case "palette-key":
            {
                // A light dismiss can have closed a palette an earlier step
                // opened: re-open one instead of sampling "closed" once,
                // and say so in the readout.
                var paletteRecovered = await EnsurePaletteOpenAsync(window);
                if (!window.TestSeamPaletteOpen) return Error(op, "the palette is not open");
                Windows.System.VirtualKey? key = ArgString(args, "key") switch
                {
                    "up" => Windows.System.VirtualKey.Up,
                    "down" => Windows.System.VirtualKey.Down,
                    "pageup" => Windows.System.VirtualKey.PageUp,
                    "pagedown" => Windows.System.VirtualKey.PageDown,
                    "enter" => Windows.System.VirtualKey.Enter,
                    "escape" => Windows.System.VirtualKey.Escape,
                    "backspace" => Windows.System.VirtualKey.Back,
                    _ => null,
                };
                if (key is not { } pressed)
                    return Error(op, "key must be up, down, pageup, pagedown, enter, escape or backspace");
                // repeat > 1 is a held key: the presses arrive back to back,
                // which is what the browse's throttle is for. intervalMs
                // spaces them out instead, the way a fast typist's arrow
                // presses land: the dispatcher runs between them, so previews
                // apply mid-run while a driver samples the screen.
                var repeat = Math.Clamp(ArgInt(args, "repeat", 1), 1, 200);
                var interval = Math.Clamp(ArgInt(args, "intervalMs", 0), 0, 1000);
                for (var i = 0; i < repeat; i++)
                {
                    // Backspace is the TextBox's own key, not one the search
                    // box's handler takes: it edits the text, which the view
                    // model hears as typing.
                    if (pressed == Windows.System.VirtualKey.Back)
                        window.TestSeamPaletteUI.TestSeamBackspace();
                    else
                        window.TestSeamPaletteUI.TestSeamKey(pressed);
                    if (interval > 0 && i < repeat - 1) await Task.Delay(interval);
                }

                // The preview lands on a later dispatcher turn, and a burst
                // lands at the end of the throttle interval; an edit of the
                // text lands when typing pauses. The ack waits for both, so
                // what the driver reads back is the settled theme.
                if (!await WaitForPaletteSettledAsync(window))
                    return Error(op, "the theme preview did not settle within 5s");
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return PaletteThemeJson(window, op, recovered: paletteRecovered);
            }

            case "consumed-close-arms":
                // Reads only: which close keys every pane in the window is
                // armed for right now.
                return ConsumedCloseArmsJson(window, manager, op);

            case "consumed-close-drive":
            {
                // One surface's consumed close, through the surface's own
                // act: the same method its KeyDown, Click or ItemClick
                // reaches, one call below the framework. No OS input.
                // "held" names the key a Click, ItemClick or framework close
                // would have been pressed with, since none is down here.
                var surface = ArgString(args, "surface") ?? "";
                var held = ParseCloseChars(ArgString(args, "held"));
                Ghostty.Input.ConsumedCloseKey.TestSeamHeldKeys = held;
                string? refused;
                bool paletteRecovered;
                try
                {
                    (refused, paletteRecovered) =
                        await DriveConsumedCloseAsync(window, manager, surface, args);
                    if (refused is not null) return Error(op, refused);
                }
                finally
                {
                    Ghostty.Input.ConsumedCloseKey.TestSeamHeldKeys = null;
                }
                return ConsumedCloseArmsJson(window, manager, op, paletteRecovered);
            }

            case "ime-trace":
            case "ime-trace-clear":
            {
                // Test-only ordering trace: what TSF actually did, in order,
                // with the sink text at each step. A live run needs this to
                // tell "the IME committed the preedit" from "we committed it
                // before the IME's result landed".
                if (LeafTerminal(manager, args) is not { } traceTerminal)
                    return Error(op, "no such tab or leaf");
                if (op == "ime-trace-clear") traceTerminal.TestSeamImeTraceReset();
                var events = traceTerminal.TestSeamImeTraceSnapshot();
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteStartArray("events");
                    foreach (var ev in events) json.WriteStringValue(ev);
                    json.WriteEndArray();
                    json.WriteEndObject();
                });
            }

            case "ime-settle-interval":
            {
                // Test-build only: the settle's poll is shorter than an IPC
                // round trip, so a harness cannot land a write between polls
                // without stretching it. Gated with the other IME ops: changing
                // it changes delivery behaviour.
                if (!_inputAllowed)
                    return Error(op, $"the IME input ops are off; set {InputEnvVar}=1 to arm them");
                var ms = ArgInt(args, "ms", 20);
                if (ms < 1 || ms > 5000) return Error(op, "ms must be 1..5000");
                Ghostty.Controls.TerminalControl.ImeSettlePollMs = ms;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("ms", ms);
                    json.WriteEndObject();
                });
            }

            case "ime-settle-fallback":
            {
                // Test-build only: the fallback a nothing-was-written settle
                // waits is the settle's other deadline, and a replay needs to
                // move it the same way it moves the grace.
                if (!_inputAllowed)
                    return Error(op, $"the IME input ops are off; set {InputEnvVar}=1 to arm them");
                var ms = ArgInt(args, "ms", 1000);
                if (ms < 1 || ms > 5000) return Error(op, "ms must be 1..5000");
                Ghostty.Controls.TerminalControl.ImeSettleFallbackMs = ms;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("ms", ms);
                    json.WriteEndObject();
                });
            }

            case "ime-settle-final-grace":
            {
                // Test-build only: the guard between "a non-ASCII result" and
                // "a write that still replaces it" is short by design, so a
                // replay needs to move it rather than sleep through it.
                if (!_inputAllowed)
                    return Error(op, $"the IME input ops are off; set {InputEnvVar}=1 to arm them");
                var ms = ArgInt(args, "ms", 50);
                if (ms < 0 || ms > 5000) return Error(op, "ms must be 0..5000");
                Ghostty.Controls.TerminalControl.ImeSettleFinalGraceMs = ms;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("ms", ms);
                    json.WriteEndObject();
                });
            }

            case "ime-set-text":
            case "ime-started":
            case "ime-changed":
            case "ime-ended":
            case "ime-commit":
            case "ime-cancel":
            case "ime-char":
            case "ime-key":
            case "ime-state":
            {
                if (LeafTerminal(manager, args) is not { } imeTerminal)
                    return Error(op, "no such tab or leaf");
                if ((op is "ime-ended" or "ime-commit" or "ime-char" or "ime-key" or "ime-started"
                        or "ime-set-text")
                    && !_inputAllowed)
                    return Error(op, $"the IME input ops are off; set {InputEnvVar}=1 to arm them");
                switch (op)
                {
                    case "ime-set-text":
                        imeTerminal.TestSeamImeSetText(ArgString(args, "text") ?? "");
                        break;
                    case "ime-started":
                        imeTerminal.TestSeamImeStarted(ArgInt(args, "start", 0));
                        break;
                    case "ime-changed":
                        imeTerminal.TestSeamImeChanged();
                        break;
                    case "ime-ended":
                        imeTerminal.TestSeamImeEnded();
                        break;
                    case "ime-commit":
                        imeTerminal.TestSeamImeCommit();
                        break;
                    case "ime-cancel":
                        imeTerminal.TestSeamImeCancel();
                        break;
                    case "ime-char":
                    {
                        var text = ArgString(args, "char");
                        if (string.IsNullOrEmpty(text))
                            return Error(op, "ime-char needs char");
                        imeTerminal.TestSeamImeChar(text[0]);
                        break;
                    }
                    case "ime-key":
                    {
                        // The key the harness presses, by virtual-key name:
                        // the same prelude a real KeyDown runs (sync, commit,
                        // spend the key when the box already applied it).
                        var name = ArgString(args, "key");
                        if (string.IsNullOrEmpty(name) ||
                            !Enum.TryParse<Windows.System.VirtualKey>(name, ignoreCase: true, out var key))
                            return Error(op, "ime-key needs key");
                        imeTerminal.TestSeamImeKey(key);
                        break;
                    }
                }
                return ImeStateJson(imeTerminal, op);
            }

            case "terminal-character":
            {
                // One character through a pane's real post-guard character
                // decision, in process: the handler half of a WM_CHAR. A
                // character the arm does not drop reaches the shell, which
                // is send-text's power, so it shares send-text's opt-in.
                if (!_inputAllowed)
                    return Error(op, $"terminal-character is off; set {InputEnvVar}=1 to arm it");
                var text = ArgString(args, "char");
                if (string.IsNullOrEmpty(text)) return Error(op, "terminal-character needs char");
                if (LeafTerminal(manager, args) is not { } terminal)
                    return Error(op, "no such tab or leaf");
                var before = terminal.TestSeamConsumedCloseArm;
                var suppressed = terminal.TestSeamCharacter(text[0]);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteString("armedBefore", before.ToString());
                    json.WriteBoolean("suppressed", suppressed);
                    json.WriteString("armed", terminal.TestSeamConsumedCloseArm.ToString());
                    json.WriteEndObject();
                });
            }

            case "terminal-key":
            case "host-key":
            {
                // The KeyDown/KeyUp halves of a key event, in process: the
                // retire OnKeyDown runs first (the release leg carries it
                // too, which a real OnKeyUp does not; HandleKeyUp reads
                // nothing it touches) and the same
                // ghostty_surface_key forward SendKeyCore makes, with the
                // scancode derived the same way from the virtual key (a
                // KeyRoutedEventArgs cannot be constructed in process).
                // `terminal-key` forwards straight to SendKeyCore;
                // `host-key` takes OnKeyDown's or OnKeyUp's real decision
                // below its routing gates, so the armed restart offer is
                // consulted before the WindowsOnly residual table -- the
                // path a user's key actually takes. `host-key` drives
                // press and release only; a repeat has no decision of its
                // own and is refused rather than forwarded blind.
                // char= delivers the WM_CHAR half right after, the order a
                // real press delivers them in, through the same
                // HandleCharacter the terminal-character op drives. A key
                // that reaches a live shell is send-text's power, so this
                // shares its opt-in. Non-extended keys only unless
                // extended=1.
                if (!_inputAllowed)
                    return Error(op, $"terminal-key is off; set {InputEnvVar}=1 to arm it");
                var vk = ArgInt(args, "vk", -1);
                if (vk is < 0 or > 0xFF)
                    return Error(op, "vk must be a virtual-key code 0..255");
                var mods = Ghostty.Core.Interop.GhosttyMods.None;
                if (ArgBool(args, "shift", false))
                    mods |= Ghostty.Core.Interop.GhosttyMods.Shift;
                if (ArgBool(args, "ctrl", false))
                    mods |= Ghostty.Core.Interop.GhosttyMods.Ctrl;
                if (ArgBool(args, "alt", false))
                    mods |= Ghostty.Core.Interop.GhosttyMods.Alt;
                if (ArgBool(args, "win", false))
                    mods |= Ghostty.Core.Interop.GhosttyMods.Super;
                var action = ArgString(args, "action") == "release"
                    ? Ghostty.Core.Interop.GhosttyInputAction.Release
                    : Ghostty.Core.Interop.GhosttyInputAction.Press;
                if (LeafTerminal(manager, args) is not { } terminal)
                    return Error(op, "no such tab or leaf");
                var extended = ArgBool(args, "extended", false);
                // The key's own character, named so the encoder can decide a key report from
                // text per mode. Zero (absent) is the real path's shape: key event, then text.
                var unshifted = ArgInt(args, "unshifted", 0);
                if (unshifted < 0 || unshifted > 0x10FFFF)
                    return Error(op, "unshifted must be a Unicode codepoint");
                var handled = op == "host-key"
                    ? terminal.TestSeamKeyDownViaHost(
                        (Windows.System.VirtualKey)vk, mods, action, extended)
                    : terminal.TestSeamKeyDown(
                        (Windows.System.VirtualKey)vk, mods, action, extended, (uint)unshifted);
                bool? suppressed = null;
                if (ArgString(args, "char") is { Length: > 0 } ch)
                    suppressed = terminal.TestSeamCharacter(ch[0]);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteNumber("vk", vk);
                    json.WriteBoolean("handled", handled);
                    if (suppressed is { } s) json.WriteBoolean("suppressed", s);
                    json.WriteEndObject();
                });
            }

            case "surface-focus":
            {
                // Focus lost/gained through the app's real focus-state setter
                // (TerminalControl.SetFocusState, what OnGotFocus and OnLostFocus
                // call), so the terminal's focus-reporting mode (1004) answers
                // CSI O / CSI I on the pty. A change the shell can see, so this
                // shares terminal-key's opt-in.
                if (!_inputAllowed)
                    return Error(op, $"surface-focus is off; set {InputEnvVar}=1 to arm it");
                if (LeafTerminal(manager, args) is not { } terminal)
                    return Error(op, "no such tab or leaf");
                var focused = ArgBool(args, "focused", false);
                var state = terminal.TestSeamSetFocus(focused);
                if (state is null)
                    return Error(op, "the surface is gone");
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("focused", state.Value);
                    json.WriteEndObject();
                });
            }

            case "terminal-retire":
            {
                // The retire a real key press performs as OnKeyDown's first
                // statement, on one pane.
                if (LeafTerminal(manager, args) is not { } terminal)
                    return Error(op, "no such tab or leaf");
                var wasArmed = terminal.RetireStaleCharacterSuppress();
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("wasArmed", wasArmed);
                    json.WriteString("armed", terminal.TestSeamConsumedCloseArm.ToString());
                    json.WriteEndObject();
                });
            }

            case "get-theme":
                // What every live view is showing, read from the config the
                // app was handed (the preview's while one is up), next to what
                // the chrome resolved and what the file says.
                return PaletteThemeJson(window, op);

            case "surface-colors":
            {
                // The renderer's config-derived pair and generation for one
                // leaf. A dormant surface is woken by the native read; a
                // leaf with no surface answers hasSurface:false without a
                // native call.
                var index = ArgInt(args, "index", -1);
                var host = window.TestSeamActivePaneHost;
                var terminal = index >= 0
                    ? host.TestSeamLeafTerminal(index)
                    : host.TestSeamLeafTerminal(host.TestSeamActiveLeafIndex);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    if (terminal is null || terminal.SurfaceHandle == IntPtr.Zero)
                    {
                        json.WriteBoolean("hasSurface", false);
                    }
                    else
                    {
                        // One lock acquisition for the pair and generation:
                        // three separate reads can mix two config swaps.
                        var colors = terminal.TestSeamSurfaceColors;
                        json.WriteBoolean("hasSurface", true);
                        WriteHex(json, "background", colors.Background);
                        WriteHex(json, "foreground", colors.Foreground);
                        json.WriteNumber("generation", colors.Generation);
                    }
                    json.WriteEndObject();
                });
            }

            case "system-color-scheme":
            {
                // Drive the same scheme transaction the OS event uses; no
                // desktop state is touched. The caller polls config-state
                // for the applied generation.
                ArmConfigChangeLog(window);
                var dark = ArgBool(args, "dark", true);
                var applied = window.TestSeamApplySystemColorScheme(dark);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("applied", applied);
                    json.WriteBoolean("pendingDark", window.TestSeamConfig.PendingDark);
                    json.WriteBoolean("appliedDark", window.TestSeamConfig.AppliedDark);
                    json.WriteNumber(
                        "appliedGeneration", window.TestSeamConfig.AppliedGeneration);
                    json.WriteNumber(
                        "schemeAttempts", window.TestSeamConfig.SchemeAttempts);
                    json.WriteEndObject();
                });
            }

            case "vstrip-resolve":
            {
                if (window.TestSeamVerticalStrip is not { } strip)
                    return Error(op, "the vertical strip is not present");
                var appTheme = ArgBool(args, "appLight", false)
                    ? ElementTheme.Light
                    : ElementTheme.Dark;
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteString("effectiveTheme", strip.TestSeamEffectiveTheme);
                    json.WriteString("stripTheme", strip.TestSeamThemeState);
                    json.WriteStartArray("keys");
                    foreach (var key in strip.TestSeamResolveKeys())
                    {
                        var resolved = strip.TestSeamResolveBrush(key, appTheme);
                        json.WriteStartObject();
                        json.WriteString("key", key);
                        WriteArgb(json, "installed", resolved.Installed);
                        WriteArgb(json, "stripDefault", resolved.StripDefault);
                        WriteArgb(json, "appDefault", resolved.AppDefault);
                        json.WriteEndObject();
                    }
                    json.WriteEndArray();
                    WriteArgb(json, "selectedFill", strip.TestSeamSelectedFill);
                    WriteArgb(json, "selectedDefault", strip.TestSeamSelectedDefault);
                    json.WriteEndObject();
                });
            }

            case "menu":
            {
                // A context menu opened with nothing clicked, so the menu a
                // harness reads is the one the product builds, by the same
                // handler. Its items are then invoked over UIA. "dismiss" is
                // the click outside: every open flyout closes.
                switch (ArgString(args, "target"))
                {
                    case "pane":
                    {
                        // The right-click's own two halves, press then
                        // release at the pane's centre: the mouse-capture
                        // gate and the armed flag both stand in the way, as
                        // they do for a real click.
                        var clicked = manager.ActiveTab.PaneHost.ActiveLeaf.Terminal().TestSeamRightClick();
                        if (clicked is null) return Error(op, "the active pane has no size yet");
                        if (clicked == false)
                            return Error(op, "the right-click did not open a menu: the program has captured the mouse");
                        break;
                    }
                    case "tab":
                    {
                        var index = ArgInt(args, "index", -1);
                        var tab = TabAt(manager, index);
                        if (tab is null) return Error(op, $"no tab at index {index}");
                        var host = window.TestSeamTabHost;
                        if (host is null)
                            return Error(op, "the horizontal strip is not the active host");
                        if (!host.TestSeamOpenTabMenu(tab))
                            return Error(op, $"tab {index} has no menu to open");
                        break;
                    }
                    case "dismiss":
                        foreach (var popup in OpenFlyoutPopups(window)) popup.IsOpen = false;
                        break;
                    default:
                        return Error(op, "target must be pane, tab or dismiss");
                }
                // ShowAt populates on Opening and lays out on a later turn,
                // so the ack waits that turn out before reading the items.
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return MenuJson(window, manager, op);
            }

            case "overview-key":
            {
                // A key pressed in the tab overview, through its own handler:
                // Escape dismisses it, Enter opens the selected tile. The
                // overview holds focus while it is up, so this is the key a
                // user presses there, with nothing actually pressed.
                if (!window.TestSeamOverviewOpen) return Error(op, "the tab overview is not open");
                Windows.System.VirtualKey? key = ArgString(args, "key") switch
                {
                    "escape" => Windows.System.VirtualKey.Escape,
                    "enter" => Windows.System.VirtualKey.Enter,
                    _ => null,
                };
                if (key is not { } pressed) return Error(op, "key must be escape or enter");
                // Read before the press: the handler only hears a real key
                // while focus is inside the overview, so a driver gates on
                // this to catch FocusGrid or the KeyDown wiring breaking.
                var focused = window.TestSeamOverviewUI.TestSeamHoldsFocus;
                var handled = window.TestSeamOverviewUI.TestSeamKey(pressed);
                // Closing re-homes focus into the active leaf on the dispatcher.
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("focusInside", focused);
                    json.WriteBoolean("handled", handled);
                    json.WriteBoolean("open", window.TestSeamOverviewOpen);
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "mouse-pos":
            case "mouse":
            {
                // The pointer and the buttons, two calls below the framework: the same
                // ghostty_surface_mouse_pos/mouse_button calls a real pointer event reaches, with
                // modifiers passed because no key is held. Nothing is focused and no OS input is
                // synthesized, so a harness can drive these while the user works.
                if (!_inputAllowed)
                    return Error(op, $"{op} is off; set {InputEnvVar}=1 to arm it");
                var index = ArgInt(args, "index", manager.IndexOf(manager.ActiveTab));
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var terminal = tab.PaneHost.ActiveLeaf.Terminal();
                var mods = Ghostty.Core.Interop.GhosttyMods.None;
                if (ArgBool(args, "shift", false)) mods |= Ghostty.Core.Interop.GhosttyMods.Shift;
                if (ArgBool(args, "ctrl", false)) mods |= Ghostty.Core.Interop.GhosttyMods.Ctrl;
                if (ArgBool(args, "alt", false)) mods |= Ghostty.Core.Interop.GhosttyMods.Alt;
                if (op == "mouse-pos")
                {
                    // The pointer's own coordinates: a drag needs motion between its press and
                    // release, and two centre moves are one point. -1 means the pane's centre.
                    var size = terminal.TestSeamPanelSize;
                    var x = ArgInt(args, "x", -1);
                    var y = ArgInt(args, "y", -1);
                    if (!terminal.TestSeamMousePos(
                            x >= 0 ? x : size.Width / 2,
                            y >= 0 ? y : size.Height / 2,
                            mods))
                        return Error(op, $"tab {index} has no live surface");
                    return OkWithState(window, manager, op);
                }
                var action = ArgString(args, "action");
                var state = action switch
                {
                    "press" => Ghostty.Core.Interop.GhosttyMouseState.Press,
                    "release" => Ghostty.Core.Interop.GhosttyMouseState.Release,
                    _ => (Ghostty.Core.Interop.GhosttyMouseState?)null,
                };
                if (state is null) return Error(op, "action must be press or release");
                // The probes number buttons as X11 does (1 left, 2 middle, 3 right); Ghostty's enum
                // orders them by its own bit history (Right = 2, Middle = 3), so map by name.
                var button = ArgInt(args, "button", 1) switch
                {
                    1 => Ghostty.Core.Interop.GhosttyMouseButton.Left,
                    2 => Ghostty.Core.Interop.GhosttyMouseButton.Middle,
                    3 => Ghostty.Core.Interop.GhosttyMouseButton.Right,
                    _ => (Ghostty.Core.Interop.GhosttyMouseButton?)null,
                };
                if (button is null) return Error(op, "button must be 1, 2 or 3");
                if (!terminal.TestSeamMouseButton(state.Value, button.Value, mods))
                    return Error(op, $"tab {index} has no live surface");
                return OkWithState(window, manager, op);
            }

            case "scroll":
            {
                // The wheel, one call below the framework: the discrete
                // notches OnPointerWheelChanged hands libghostty, with no
                // pointer over anything and nothing focused.
                var notches = ArgInt(args, "notches", 0);
                if (notches is 0 or < -50 or > 50)
                    return Error(op, "notches must be -50..50 and not 0");
                var index = ArgInt(args, "index", manager.IndexOf(manager.ActiveTab));
                var tab = TabAt(manager, index);
                if (tab is null) return Error(op, $"no tab at index {index}");
                var terminal = tab.PaneHost.ActiveLeaf.Terminal();
                var before = terminal.TestSeamViewport;
                if (!terminal.TestSeamScroll(notches))
                    return Error(op, $"tab {index} has no live surface");
                // libghostty reports the new viewport from its own thread, so
                // the ack waits (briefly) for the offset to move. It may not:
                // at the top or bottom there is nowhere to go, which the
                // driver judges from the numbers.
                var after = before;
                var deadline = Environment.TickCount64 + 1_500;
                while (Environment.TickCount64 < deadline)
                {
                    await Task.Delay(30);
                    after = terminal.TestSeamViewport;
                    if (after.Offset != before.Offset) break;
                }
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteStartObject("viewport");
                    json.WriteNumber("total", after.Total);
                    json.WriteNumber("len", after.Len);
                    json.WriteNumber("offsetBefore", before.Offset);
                    json.WriteNumber("offsetAfter", after.Offset);
                    json.WriteEndObject();
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "search-key":
            {
                // A key pressed in the active pane's search needle box,
                // through the box's own handler: Enter is next, Enter with
                // shift is previous, Escape closes the bar. Shift is passed
                // because no key is actually held.
                var bar = manager.ActiveTab.PaneHost.ActiveLeaf.Terminal().TestSeamSearchBar;
                if (bar.Visibility != Microsoft.UI.Xaml.Visibility.Visible)
                    return Error(op, "the search bar is not open");
                Windows.System.VirtualKey? key = ArgString(args, "key") switch
                {
                    "enter" => Windows.System.VirtualKey.Enter,
                    "escape" => Windows.System.VirtualKey.Escape,
                    _ => null,
                };
                if (key is not { } pressed) return Error(op, "key must be enter or escape");
                // Read before the press: a real key reaches this handler only
                // while the needle box has focus.
                var focused = bar.TestSeamNeedleFocused;
                var handled = bar.TestSeamNeedleKey(pressed, ArgBool(args, "shift", false));
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    json.WriteBoolean("needleFocused", focused);
                    json.WriteBoolean("handled", handled);
                    WriteState(json, window, manager);
                    json.WriteEndObject();
                });
            }

            case "high-contrast":
            {
                // HighContrastMonitor's own call, without an OS flip: the
                // palette given ("#rrggbb" each), or none with off=true. The
                // answer is the state right after the call, which is before
                // any reload the call scheduled for later has run.
                Ghostty.Core.Accessibility.HighContrastColors? colors = null;
                if (!ArgBool(args, "off", false))
                {
                    var parts = new uint[4];
                    string[] names = ["background", "foreground", "selectionBackground", "selectionForeground"];
                    for (var i = 0; i < names.Length; i++)
                    {
                        if (ParseColorRef(ArgString(args, names[i])) is not { } value)
                            return Error(op, $"'{names[i]}' must be #rrggbb");
                        parts[i] = value;
                    }
                    colors = new Ghostty.Core.Accessibility.HighContrastColors(parts[0], parts[1], parts[2], parts[3]);
                }
                ArmConfigChangeLog(window);
                window.TestSeamConfig.SetHighContrastOverride(colors);
                return ConfigStateJson(window, op, applied: null);
            }

            case "reload-config":
            {
                // The service's own Reload, as a reload-config action runs
                // it. Answers whether it applied.
                ArmConfigChangeLog(window);
                var applied = window.TestSeamConfig.Reload();
                return ConfigStateJson(window, op, applied);
            }

            case "config-state":
                // The live config now, and every applied reload since the
                // log was armed, each as it stood the moment it applied.
                ArmConfigChangeLog(window);
                return ConfigStateJson(window, op, applied: null);

            case "notices":
                // The app's active in-window notices, one entry per banner,
                // keyed the way the features key them. This is how a
                // harness asserts the missing-config notice (a concluded
                // config-file deletion's banner) without a screen to look
                // at.
                return Json(json =>
                {
                    json.WriteStartObject();
                    json.WriteBoolean("ok", true);
                    json.WriteString("op", op);
                    var active = App.NotificationService?.Active;
                    json.WriteNumber("count", active?.Count ?? 0);
                    json.WriteStartArray("notices");
                    if (active is not null)
                    {
                        foreach (var notice in active)
                        {
                            json.WriteStartObject();
                            json.WriteString("dedupKey", notice.DedupKey ?? "");
                            json.WriteString("title", notice.Title);
                            json.WriteString("message", notice.Message);
                            json.WriteNumber("actions", notice.Actions.Count);
                            json.WriteEndObject();
                        }
                    }
                    json.WriteEndArray();
                    json.WriteEndObject();
                });

            default:
                return Error(op, $"unknown op '{op}'");
        }
    }

    /// <summary>
    /// The theme readout: the file's `theme`, whether a palette preview is
    /// up and which, the terminal's colours as the live native config states
    /// them, the chrome's resolved colours, and the palette UI's own state.
    /// `recovered` says the palette was re-opened for this read after a
    /// light dismiss.
    /// </summary>
    private static string PaletteThemeJson(
        MainWindow window, string op, (bool Pending, int Count, int Applies)? atLastKey = null,
        bool recovered = false)
        => Json(json =>
        {
            var config = window.TestSeamConfig;
            var vm = window.TestSeamPaletteVm;
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            if (recovered) json.WriteBoolean("recovered", true);
            if (atLastKey is { } last)
            {
                json.WriteStartObject("atLastKey");
                json.WriteBoolean("filterPending", last.Pending);
                json.WriteNumber("count", last.Count);
                json.WriteNumber("previewApplies", last.Applies);
                json.WriteEndObject();
            }
            json.WriteString("configTheme", config.CurrentTheme);
            json.WriteBoolean("previewing", config.IsPreviewingTheme);
            if (config.PreviewThemeName is { } previewed) json.WriteString("previewTheme", previewed);
            else json.WriteNull("previewTheme");
            WriteHex(json, "nativeBackground", config.GetLiveNativeColor("background"));
            WriteHex(json, "nativeForeground", config.GetLiveNativeColor("foreground"));
            WriteHex(json, "background", config.BackgroundColor);
            WriteHex(json, "foreground", config.ForegroundColor);
            WriteHex(json, "cursor", config.CursorColor);
            WriteHex(json, "cursorText", config.CursorTextColor);
            // The strip's selected tab is painted with the terminal
            // background, so beside the values above it says whether the
            // strip and the content describe the same theme in this one
            // readout (issue #1121: they used to land visibly apart).
            WriteHex(json, "stripFill", window.TestSeamStripSelectionFill);
            json.WriteString("windowTheme", config.WindowTheme);
            json.WriteBoolean("foregroundExplicit", config.LiveForegroundIsExplicit);
            json.WriteBoolean("colorScheme", config.AppliedDark);
            json.WriteBoolean("pendingScheme", config.PendingDark);
            json.WriteNumber("appliedGeneration", config.AppliedGeneration);
            if (config.PreHighContrastPair is { } preHc)
            {
                WriteHex(json, "preHcBackground", preHc.Background);
                WriteHex(json, "preHcForeground", preHc.Foreground);
                if (config.PreHighContrastForegroundExplicit is { } explicitHc)
                    json.WriteBoolean("preHcForegroundExplicit", explicitHc);
                else
                    json.WriteNull("preHcForegroundExplicit");
            }
            else
            {
                WriteHex(json, "preHcBackground", null);
                WriteHex(json, "preHcForeground", null);
                json.WriteNull("preHcForegroundExplicit");
            }
            var activeTerminal = window.TestSeamActivePaneHost.TestSeamLeafTerminal(
                window.TestSeamActivePaneHost.TestSeamActiveLeafIndex);
            var surfaceColors = activeTerminal?.TestSeamSurfaceColors ?? (null, null, 0);
            var surfaceBackground = surfaceColors.Background;
            var surfaceForeground = surfaceColors.Foreground;
            WriteHex(json, "surfaceBackground", surfaceBackground);
            WriteHex(json, "surfaceForeground", surfaceForeground);
            json.WriteNumber("surfaceGeneration", surfaceColors.Generation);
            if (surfaceBackground is { } sb && surfaceForeground is { } sf)
                json.WriteNumber("terminalContrast",
                    Math.Round(ThemeResolution.ContrastRatio(sb, sf), 2));
            else
                json.WriteNull("terminalContrast");
            json.WriteStartArray("palette");
            foreach (var entry in config.AnsiPalette) json.WriteStringValue($"#{entry:X6}");
            json.WriteEndArray();
            json.WriteStartObject("paletteUi");
            json.WriteBoolean("open", vm?.IsOpen ?? false);
            json.WriteString("mode", vm?.Mode.ToString() ?? "");
            json.WriteString("selected", vm?.SelectedCommand?.Title ?? "");
            if (vm?.SelectedThemeName is { } highlighted) json.WriteString("selectedTheme", highlighted);
            else json.WriteNull("selectedTheme");
            json.WriteNumber("count", vm?.FilteredCommands.Count ?? 0);
            json.WriteString("status", vm?.StatusText ?? "");
            // The theme list's filter: the text in the box, whether a
            // filter is still waiting for typing to pause, the list before
            // and after filtering, the no-match line, and how many previews
            // this browse has applied (typing a word should add one).
            json.WriteString("searchText", window.TestSeamPaletteUI.TestSeamSearchText);
            json.WriteBoolean("filterPending", vm?.IsThemeFilterPending ?? false);
            json.WriteNumber("total", vm?.ThemeCount ?? 0);
            json.WriteStartArray("names");
            if (vm?.Mode == Commands.PaletteMode.Theme)
            {
                foreach (var item in vm.FilteredCommands)
                    if (item.ThemeName is { } name) json.WriteStringValue(name);
            }
            json.WriteEndArray();
            if (window.TestSeamPaletteUI.TestSeamNoMatch is { } noMatch) json.WriteString("noMatch", noMatch);
            else json.WriteNull("noMatch");
            json.WriteNumber("previewApplies", vm?.ThemePreviewApplies ?? 0);
            WritePaletteLook(json, window);
            json.WriteEndObject();
            // Where the active terminal is on screen, in the physical pixels
            // a capture is taken in, so a pixel oracle can check that the
            // terminal itself repainted and not only the config handed to it.
            WriteTerminalRect(json, window);
            WriteState(json, window, window.TabManager);
            json.WriteEndObject();
        });

    /// <summary>
    /// How the palette looks, inside paletteUi: the light/dark variant it is
    /// drawn in, the footer hint and the search box's and list's names, the
    /// card's rect, and every realized theme row as drawn (badge, accessible
    /// name, hint, swatch colours and the screen rects of its swatch parts),
    /// so a pixel oracle can check the row against the theme file.
    /// </summary>
    private static void WritePaletteLook(Utf8JsonWriter json, MainWindow window)
    {
        var ui = window.TestSeamPaletteUI;

        // Everything is read before anything is written, so a readout that
        // cannot be taken is reported beside the rest (lookError, with its
        // whole stack) instead of failing the op and hiding every other one.
        string? elementTheme = null, hint = null, searchName = null, placeholder = null, listName = null;
        (int X, int Y, int W, int H)? card = null;
        IReadOnlyList<Controls.CommandPalette.CommandPaletteControl.TestSeamThemeRow> rows = [];
        string? lookError = null;
        try
        {
            elementTheme = ui.TestSeamElementTheme;
            hint = ui.TestSeamFooterHint;
            (searchName, placeholder) = ui.TestSeamSearchBox;
            listName = ui.TestSeamListName;
            // Geometry only while the palette is up: a closed popup's card
            // and rows have no place on screen to report.
            if (window.TestSeamPaletteOpen)
            {
                card = ElementRect(window, ui.TestSeamCard);
                rows = ui.TestSeamThemeRows();
            }
        }
        catch (Exception ex)
        {
            // Describe names the type even when the message is empty; the
            // whole stack follows, because a WinRT failure's top frame is
            // only the throw helper.
            lookError = Describe(ex) + " | " + ex.StackTrace;
        }

        json.WriteString("elementTheme", elementTheme);
        json.WriteBoolean("tracksWindowTheme", ui.TestSeamTracksWindowTheme);
        json.WriteString("hint", hint);
        json.WriteString("searchName", searchName);
        json.WriteString("placeholder", placeholder);
        json.WriteString("listName", listName);
        if (lookError is not null) json.WriteString("lookError", lookError);
        if (card is { } cardPx)
        {
            json.WritePropertyName("card");
            WriteRectValue(json, cardPx);
        }
        else json.WriteNull("card");

        json.WriteStartArray("rows");
        foreach (var row in rows)
        {
            json.WriteStartObject();
            json.WriteString("theme", row.Theme);
            json.WriteBoolean("current", row.Current);
            json.WriteBoolean("selected", row.Selected);
            json.WriteString("badge", row.Badge);
            json.WriteString("automationName", row.AutomationName);
            if (row.HelpText is { } help) json.WriteString("helpText", help);
            else json.WriteNull("helpText");
            json.WriteString("hint", row.Hint);
            json.WriteBoolean("painted", row.Painted);
            if (row.Swatch is { } swatch)
            {
                json.WriteStartObject("colors");
                json.WriteString("background", $"#{swatch.Background:X6}");
                json.WriteString("foreground", $"#{swatch.Foreground:X6}");
                json.WriteString("cursor", $"#{swatch.Cursor:X6}");
                json.WriteStartArray("palette");
                foreach (var entry in swatch.Palette) json.WriteStringValue($"#{entry:X6}");
                json.WriteEndArray();
                json.WriteEndObject();
            }
            else json.WriteNull("colors");
            WriteElementRect(json, "row", window, row.Container);
            WriteElementRect(json, "swatch", window, row.Tile);
            WriteElementRect(json, "sample", window, row.Sample);
            WriteElementRect(json, "cursor", window, row.Cursor);
            json.WriteStartArray("strip");
            foreach (var cell in row.Strip)
            {
                if (ElementRect(window, cell) is { } px) WriteRectValue(json, px);
                else json.WriteNullValue();
            }
            json.WriteEndArray();
            json.WriteEndObject();
        }
        json.WriteEndArray();
    }

    private static (int X, int Y, int W, int H)? ElementRect(MainWindow window, Microsoft.UI.Xaml.FrameworkElement element)
    {
        if (element.ActualWidth <= 0 || element.ActualHeight <= 0) return null;
        try
        {
            return window.TestSeamToScreenPixels(
                new Windows.Foundation.Rect(0, 0, element.ActualWidth, element.ActualHeight), element);
        }
        catch (System.Runtime.InteropServices.COMException)
        {
            // An element between layouts (a recycled row) has no rect yet.
            return null;
        }
    }

    private static void WriteElementRect(Utf8JsonWriter json, string name, MainWindow window, Microsoft.UI.Xaml.FrameworkElement element)
    {
        if (ElementRect(window, element) is { } px)
        {
            json.WritePropertyName(name);
            WriteRectValue(json, px);
        }
        else json.WriteNull(name);
    }

    private static void WriteRectValue(Utf8JsonWriter json, (int X, int Y, int W, int H) px)
    {
        json.WriteStartObject();
        json.WriteNumber("x", px.X);
        json.WriteNumber("y", px.Y);
        json.WriteNumber("w", px.W);
        json.WriteNumber("h", px.H);
        json.WriteEndObject();
    }

    /// <summary>
    /// Every applied reload since the log was armed: the live native
    /// background and the High Contrast background the service reports,
    /// recorded when that reload's ConfigChanged fan-out runs. Reload POSTS
    /// the fan-out to the dispatcher, so an entry is taken a dispatcher turn
    /// after the reload applied. It still precedes anything that reacts to
    /// the change (HighContrastMonitor, which on a desktop with High Contrast
    /// off asks for no palette again, is posted from inside the fan-out), but
    /// an item already queued between the reload and its fan-out can move the
    /// live config first. That errs toward a missed palette, a false red,
    /// never a false green. Because the entry is late, an op's own answer is
    /// the place to read what a reload did synchronously, not this log.
    /// </summary>
    private static readonly List<(uint? Native, uint? HighContrast)> ConfigChanges = new();
    private static bool _configChangeLogArmed;

    private static void ArmConfigChangeLog(MainWindow window)
    {
        if (_configChangeLogArmed) return;
        _configChangeLogArmed = true;
        window.TestSeamConfig.ConfigChanged += config =>
        {
            var service = (Ghostty.Services.ConfigService)config;
            ConfigChanges.Add((service.GetLiveNativeColor("background"), service.HighContrastBackground));
        };
    }

    private static string ConfigStateJson(MainWindow window, string op, bool? applied)
        => Json(json =>
        {
            var config = window.TestSeamConfig;
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            if (applied is { } a) json.WriteBoolean("applied", a);
            WriteHex(json, "nativeBackground", config.GetLiveNativeColor("background"));
            WriteHex(json, "highContrastBackground", config.HighContrastBackground);
            json.WriteBoolean("appliedDark", config.AppliedDark);
            json.WriteBoolean("pendingDark", config.PendingDark);
            json.WriteNumber("appliedGeneration", config.AppliedGeneration);
            json.WriteNumber("schemeAttempts", config.SchemeAttempts);
            json.WriteStartArray("changes");
            foreach (var (native, highContrast) in ConfigChanges)
            {
                json.WriteStartObject();
                WriteHex(json, "nativeBackground", native);
                WriteHex(json, "highContrastBackground", highContrast);
                json.WriteEndObject();
            }
            json.WriteEndArray();
            json.WriteEndObject();
        });

    /// <summary>"#rrggbb" to a Win32 COLORREF (0x00BBGGRR), or null.</summary>
    private static uint? ParseColorRef(string? hex)
    {
        if (hex is not { Length: 7 } || hex[0] != '#') return null;
        if (!uint.TryParse(hex.AsSpan(1), System.Globalization.NumberStyles.HexNumber,
                System.Globalization.CultureInfo.InvariantCulture, out var rgb))
            return null;
        var r = (rgb >> 16) & 0xFF;
        var g = (rgb >> 8) & 0xFF;
        var b = rgb & 0xFF;
        return (b << 16) | (g << 8) | r;
    }
    private static void WriteHex(Utf8JsonWriter json, string name, uint? rgb)
    {
        if (rgb is { } value) json.WriteString(name, $"#{value:X6}");
        else json.WriteNull(name);
    }

    private static void WriteArgb(Utf8JsonWriter json, string name, uint? argb)
    {
        if (argb is { } value) json.WriteString(name, $"#{value:X8}");
        else json.WriteNull(name);
    }

    /// <summary>
    /// The active leaf's rect in physical screen pixels, or null when it
    /// cannot be placed (no content root yet, or the conversion refused).
    /// </summary>
    private static void WriteTerminalRect(Utf8JsonWriter json, MainWindow window)
    {
        Windows.Foundation.Rect? leaf = null;
        if (window.TestSeamRoot is { } root)
        {
            var host = window.TestSeamActivePaneHost;
            var wanted = host.TestSeamActiveLeafIndex;
            var index = 0;
            foreach (var rect in host.TestSeamLeafRects)
            {
                // The first leaf stands in until the active one is reached.
                if (leaf is null || index == wanted) leaf = rect;
                if (index == wanted) break;
                index++;
            }
            if (leaf is { } dip && window.TestSeamToScreenPixels(dip, root) is { } px)
            {
                json.WriteStartObject("terminalRect");
                json.WriteNumber("x", px.X);
                json.WriteNumber("y", px.Y);
                json.WriteNumber("w", px.W);
                json.WriteNumber("h", px.H);
                json.WriteEndObject();
                return;
            }
        }
        json.WriteNull("terminalRect");
    }

    // ---- responses ---------------------------------------------------

    /// <summary>
    /// The one drag response: every gesture command answers with where the
    /// row landed and the manager order it left, plus the gesture-clock
    /// timestamps when the walker recorded them (the paced drag's commit
    /// and release, for a filming driver to align frames against).
    /// </summary>
    private static string DragJson(string op, TestSeamDragOutcome outcome)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", outcome.Ok);
            json.WriteString("op", op);
            if (outcome.Error is { } error) json.WriteString("error", error);
            json.WriteNumber("landed", outcome.Landed);
            json.WriteBoolean("pinned", outcome.Pinned);
            // The join gesture's two answers: what the ring had reached
            // by the release, and the group the release actually landed
            // the row in -- read off the manager, so a driver asserts the
            // commit rather than the promise.
            if (outcome.Armed is { } armed) json.WriteBoolean("armed", armed);
            if (outcome.Group is { } group) json.WriteString("group", group);
            if (outcome.CommitMs >= 0) json.WriteNumber("commitMs", outcome.CommitMs);
            if (outcome.ReleaseMs >= 0) json.WriteNumber("releaseMs", outcome.ReleaseMs);
            json.WriteStartArray("order");
            foreach (var title in outcome.Order)
                json.WriteStringValue(title);
            json.WriteEndArray();
            json.WriteEndObject();
        });

    /// <summary>
    /// The focus/chord response: where the router read focus, whether the
    /// chord was dispatched (absent when the op only moved focus), and the
    /// state it left behind.
    /// </summary>
    private static string OkWithFocus(
        MainWindow window, TabManager manager, string op, string focus, bool? dispatched)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            json.WriteString("focus", focus);
            json.WriteNumber("routedKeyDowns", window.TestSeamRoutedKeyDowns);
            if (dispatched is { } settled) json.WriteBoolean("dispatched", settled);
            WriteState(json, window, manager);
            json.WriteEndObject();
        });

    /// <summary>
    /// Where one header part sits, in the physical screen pixels a capture
    /// is taken in, plus the foreground the ink pass assigned that tab --
    /// the claim, next to the coordinates that let a harness check it was
    /// honoured. No tag, no "fg": an absent expectation is not #000000.
    /// </summary>
    private static string RectJson(
        string op, string part, (int X, int Y, int W, int H) rect, uint? fg)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            json.WriteString("part", part);
            json.WriteNumber("x", rect.X);
            json.WriteNumber("y", rect.Y);
            json.WriteNumber("w", rect.W);
            json.WriteNumber("h", rect.H);
            if (fg is { } rgb) json.WriteString("fg", $"#{rgb:X6}");
            json.WriteEndObject();
        });

    /// <summary>
    /// One frame of the layout-switch filmstrip: the manager state every
    /// op reports, plus the rendered inventory of BOTH hosts and what the
    /// morph layer is carrying.
    ///
    /// Both hosts always, never just the live one: a switch is exactly the
    /// stretch where both are on screen at once, and the defects worth
    /// catching (a collapsed run rendering its members, a row flying
    /// outside its strip, a selected tab that is briefly nowhere) live in
    /// that overlap.
    /// </summary>
    private static string LayoutFrameJson(MainWindow window, TabManager manager)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", "layout-frame");
            // The app's own clock, so frames order by something the driver
            // did not have to guess from its own send time.
            json.WriteNumber("appMs", Environment.TickCount64);
            WriteState(json, window, manager);

            json.WriteStartObject("render");
            json.WriteNumber("morphLayer", window.TestSeamMorphLayerCount);
            var root = window.TestSeamRoot;
            var (horizontal, vertical) = window.TestSeamHosts;
            WriteHost(json, "horizontal", root, horizontal);
            WriteHost(json, "vertical", root, vertical);

            WriteChrome(json, "captionFill", root, window.TestSeamCaptionFill);

            // The join. Measured in the same space as the rows above, which is
            // the whole point: the active row's span and its cover's span are
            // two numbers that must be one, and a driver comparing them has to
            // get both without converting between coordinate systems of its
            // own invention.
            var (hSeam, vSeam) = window.TestSeamCovers;
            WriteChrome(json, "seamHorizontal", root, hSeam);
            WriteChrome(json, "seamVertical", root, vSeam);
            json.WriteEndObject();

            json.WriteEndObject();
        });

    /// <summary>
    /// One chrome rectangle, measured exactly the way a strip row is, so
    /// what a film shows can be lined up against where the chrome
    /// actually was without either being described in its own private
    /// units.
    /// </summary>
    private static void WriteChrome(
        Utf8JsonWriter json, string name,
        Microsoft.UI.Xaml.FrameworkElement? root, Microsoft.UI.Xaml.FrameworkElement element)
    {
        var measured = root is null
            ? default
            : Ghostty.Testing.TestSeamStripRowMeasure.Row(
                root, element, "chrome", name, null, false);
        json.WriteStartObject(name);
        json.WriteBoolean("shown", measured.Shown);
        json.WriteNumber("alpha", Math.Round(measured.Alpha, 4));
        json.WriteNumber("x", Math.Round(measured.Bounds.X, 1));
        json.WriteNumber("y", Math.Round(measured.Bounds.Y, 1));
        json.WriteNumber("w", Math.Round(measured.Bounds.Width, 1));
        json.WriteNumber("h", Math.Round(measured.Bounds.Height, 1));
        json.WriteEndObject();
    }

    private static void WriteHost(
        Utf8JsonWriter json, string name,
        Microsoft.UI.Xaml.FrameworkElement? root, Ghostty.Tabs.ITabHost host)
    {
        json.WriteStartObject(name);
        var element = host.HostElement;
        json.WriteBoolean(
            "visible",
            element.Visibility == Microsoft.UI.Xaml.Visibility.Visible);
        json.WriteNumber("opacity", element.Opacity);
        // The host's own rect, so "is this row inside its strip?" is
        // answerable from the frame alone rather than from a lane width
        // the driver would have to reconstruct.
        var lane = root is null
            ? default
            : Ghostty.Testing.TestSeamStripRowMeasure.Row(
                root, element, "host", name, null, false);
        json.WriteNumber("hx", Math.Round(lane.Bounds.X, 1));
        json.WriteNumber("hy", Math.Round(lane.Bounds.Y, 1));
        json.WriteNumber("hw", Math.Round(lane.Bounds.Width, 1));
        json.WriteNumber("hh", Math.Round(lane.Bounds.Height, 1));
        json.WriteStartArray("rows");
        // No root means no window content, which only happens mid-teardown.
        // An empty inventory is the honest answer, not a throw.
        if (root is not null)
        {
            foreach (var row in host.TestSeamRows(root))
            {
                json.WriteStartObject();
                json.WriteString("kind", row.Kind);
                json.WriteString("label", row.Label);
                if (row.Group is { } group) json.WriteString("group", group);
                json.WriteBoolean("active", row.Active);
                json.WriteBoolean("shown", row.Shown);
                json.WriteNumber("alpha", Math.Round(row.Alpha, 4));
                json.WriteNumber("x", Math.Round(row.Bounds.X, 1));
                json.WriteNumber("y", Math.Round(row.Bounds.Y, 1));
                json.WriteNumber("w", Math.Round(row.Bounds.Width, 1));
                json.WriteNumber("h", Math.Round(row.Bounds.Height, 1));
                json.WriteEndObject();
            }
        }
        json.WriteEndArray();
        json.WriteEndObject();
    }

    /// <summary>
    /// The open flyouts: a popup whose presenter is a menu's or a flyout's.
    /// The palette, the switcher and the overview are popups too, and are
    /// left alone, so "dismiss" cannot close an overlay a click outside a
    /// menu would not.
    /// </summary>
    private static List<Microsoft.UI.Xaml.Controls.Primitives.Popup> OpenFlyoutPopups(MainWindow window)
    {
        var result = new List<Microsoft.UI.Xaml.Controls.Primitives.Popup>();
        if (window.TestSeamRoot?.XamlRoot is not { } root) return result;
        foreach (var popup in Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(root))
        {
            if (FlyoutPresenterOf(popup.Child) is not null) result.Add(popup);
        }
        return result;
    }

    /// <summary>
    /// The presenter at the top of a popup's tree: the popup's child or a
    /// hop or two under it, depending on the chrome WinUI wraps it in.
    /// </summary>
    private static Microsoft.UI.Xaml.Controls.Control? FlyoutPresenterOf(
        Microsoft.UI.Xaml.DependencyObject? node)
    {
        for (var depth = 0; node is not null && depth < 3; depth++)
        {
            if (node is Microsoft.UI.Xaml.Controls.MenuFlyoutPresenter
                or Microsoft.UI.Xaml.Controls.FlyoutPresenter)
            {
                return (Microsoft.UI.Xaml.Controls.Control)node;
            }
            node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(node) > 0
                ? Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(node, 0)
                : null;
        }
        return null;
    }

    /// <summary>"return", "escape", "space" (comma-separated for more than one).</summary>
    private static Ghostty.Core.Input.ConsumedCloseChars? ParseCloseChars(string? text)
    {
        if (string.IsNullOrEmpty(text)) return null;
        var chars = Ghostty.Core.Input.ConsumedCloseChars.None;
        foreach (var part in text.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            chars |= part switch
            {
                "return" or "enter" => Ghostty.Core.Input.ConsumedCloseChars.Return,
                "escape" => Ghostty.Core.Input.ConsumedCloseChars.Escape,
                "space" => Ghostty.Core.Input.ConsumedCloseChars.Space,
                _ => Ghostty.Core.Input.ConsumedCloseChars.None,
            };
        }
        return chars;
    }

    private static Windows.System.VirtualKey? ParseCloseKey(string? text) => text switch
    {
        "enter" => Windows.System.VirtualKey.Enter,
        "escape" => Windows.System.VirtualKey.Escape,
        "space" => Windows.System.VirtualKey.Space,
        _ => null,
    };

    /// <summary>
    /// The terminal at args.tab (default the active tab) and args.leaf, a
    /// leaf index in PaneTree order (default the tab's active leaf).
    /// </summary>
    private static Ghostty.Controls.TerminalControl? LeafTerminal(TabManager manager, JsonElement args)
    {
        var tab = TabAt(manager, ArgInt(args, "tab", manager.IndexOf(manager.ActiveTab)));
        if (tab is null) return null;
        var leafIndex = ArgInt(args, "leaf", -1);
        if (leafIndex < 0) return tab.PaneHost.ActiveLeaf.Terminal();
        var leaves = Ghostty.Core.Panes.PaneTree.Leaves(((PaneHost)tab.PaneHost).RootNode).ToList();
        return leafIndex < leaves.Count ? leaves[leafIndex].Terminal() : null;
    }

    /// <summary>Every pane's arm, by tab and leaf, and which surfaces are up.</summary>
    private static string ConsumedCloseArmsJson(
        MainWindow window, TabManager manager, string op, bool paletteRecovered = false) => Json(json =>
    {
        json.WriteStartObject();
        json.WriteBoolean("ok", true);
        json.WriteString("op", op);
        if (paletteRecovered) json.WriteBoolean("recovered", true);
        json.WriteBoolean("paletteOpen", window.TestSeamPaletteOpen);
        json.WriteBoolean("overviewOpen", window.TestSeamOverviewOpen);
        json.WriteNumber("activeTab", manager.IndexOf(manager.ActiveTab));
        json.WriteStartArray("panes");
        for (var t = 0; t < manager.Tabs.Count; t++)
        {
            var leaves = Ghostty.Core.Panes.PaneTree.Leaves(((PaneHost)manager.Tabs[t].PaneHost).RootNode).ToList();
            for (var l = 0; l < leaves.Count; l++)
            {
                json.WriteStartObject();
                json.WriteNumber("tab", t);
                json.WriteNumber("leaf", l);
                json.WriteString("armed", leaves[l].Terminal().TestSeamConsumedCloseArm.ToString());
                json.WriteEndObject();
            }
        }
        json.WriteEndArray();
        json.WriteEndObject();
    });

    /// <summary>
    /// Waits for the command palette to be open: true when it is open by
    /// the budget's end. Open is synchronous, so a false here means a
    /// toggle that failed to open one, not a slow one.
    /// </summary>
    private static async Task<bool> WaitForPaletteOpenAsync(MainWindow window)
    {
        for (var i = 0; i < 200 && !window.TestSeamPaletteOpen; i++)
            await Task.Delay(25);
        return window.TestSeamPaletteOpen;
    }

    /// <summary>
    /// The palette, open. A light dismiss (a press outside the popup, a
    /// focus disturbance) can close a palette an earlier step opened, and
    /// a driver that then samples once reads "closed" and fails a scenario
    /// whose product behaviour is fine. Re-open one instead and say so, so
    /// a driver can tell a recovery from a palette that survived. Returns
    /// false when the palette was already open or could not be opened.
    /// </summary>
    private static async Task<bool> EnsurePaletteOpenAsync(MainWindow window)
    {
        if (window.TestSeamPaletteOpen) return false;
        window.TestSeamTogglePalette();
        var open = await WaitForPaletteOpenAsync(window);
        if (open) await WaitForLowPriorityAsync(window.DispatcherQueue);
        return open;
    }

    /// <summary>
    /// Drives one surface's consumed close. Returns a refusal, or null when
    /// the close ran, with whether the palette had to be re-opened. Each
    /// case reaches the act the surface's own handler reaches, so a surface
    /// whose act stops raising the signal fails here.
    /// </summary>
    private static async Task<(string? Refusal, bool PaletteRecovered)> DriveConsumedCloseAsync(
        MainWindow window, TabManager manager, string surface, JsonElement args)
    {
        var key = ParseCloseKey(ArgString(args, "key"));
        var paletteRecovered = false;
        switch (surface)
        {
            case "palette":
            {
                // key=escape or enter: the search box's own key handler.
                // Enter with no match selected runs nothing, which is the
                // point: the signal comes before the act. A light dismiss
                // can have closed a palette an earlier step opened: re-open
                // one instead of sampling "closed" once, and say it in the
                // ack.
                paletteRecovered = await EnsurePaletteOpenAsync(window);
                if (!window.TestSeamPaletteOpen) return ("the palette is not open", false);
                if (key is not ({ } k and (Windows.System.VirtualKey.Escape or Windows.System.VirtualKey.Enter)))
                    return ("palette takes key=escape or key=enter", false);
                window.TestSeamPaletteUI.TestSeamKey(k);
                break;
            }
            case "palette-item":
                // An invoked result row: ItemClick's act, with "held" naming
                // the key that invoked it.
                paletteRecovered = await EnsurePaletteOpenAsync(window);
                if (!window.TestSeamPaletteOpen) return ("the palette is not open", false);
                window.TestSeamPaletteUI.TestSeamActivate();
                break;
            case "search":
            {
                // key=escape: the needle box's and the bar's Escape. Without
                // a key: the close button's Click, with "held".
                var terminal = LeafTerminal(manager, args);
                if (terminal is null) return ("no such tab or leaf", false);
                terminal.OpenSearch();
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                if (key == Windows.System.VirtualKey.Escape) terminal.TestSeamSearchBar.TestSeamNeedleKey(Windows.System.VirtualKey.Escape, shift: false);
                else if (key is null) terminal.TestSeamSearchBar.TestSeamCloseClick();
                else return ("search takes key=escape or no key (the close button)", false);
                break;
            }
            case "overview":
            {
                // key=escape or enter: the overview's KeyDown. Without a
                // key: a tile's ItemClick, with "held".
                if (!window.TestSeamOverviewOpen)
                {
                    window.TestSeamShowOverview();
                    await WaitForLowPriorityAsync(window.DispatcherQueue);
                }
                if (!window.TestSeamOverviewOpen) return ("the overview did not open", false);
                var ran = key is { } k
                    ? window.TestSeamOverviewUI.TestSeamKey(k)
                    : window.TestSeamOverviewUI.TestSeamTileClick();
                if (!ran) return ("the overview had no selected tile to choose", false);
                break;
            }
            case "shelf":
            {
                // key=enter or space on a pinned row of the vertical strip.
                var strip = window.TestSeamVerticalStrip;
                if (strip is null) return ("the vertical strip is not the active host", false);
                var tab = TabAt(manager, ArgInt(args, "index", -1));
                if (tab is null) return ("no tab at index", false);
                if (key is not { } k || !strip.TestSeamShelfKey(tab, k))
                    return ("shelf takes a pinned tab's index and key=enter or key=space", false);
                break;
            }
            case "strip-select":
            {
                // A tab row's selection, the act MUXC's (vertical) or
                // TabView's (horizontal) Enter and Space reach, with "held".
                var tab = TabAt(manager, ArgInt(args, "index", -1));
                if (tab is null) return ("no tab at index", false);
                if (window.TestSeamVerticalStrip is { } strip) strip.TestSeamNavSelect(tab);
                else if (window.TestSeamTabHost is { } host) host.TestSeamSelect(tab);
                else return ("no tab strip", false);
                break;
            }
            case "notice":
            {
                // A notice raised from a command: its bar takes focus. With
                // key=enter or space, the bar's own KeyDown act; without a
                // key, a dismiss while the bar holds focus (an action button
                // or the close button), with "held".
                if (Ghostty.App.NotificationService is not { } service) return ("no notification service", false);
                var notice = new Ghostty.Core.Notifications.Notice
                {
                    Title = "consumed-close seam notice",
                    FocusOnShow = true,
                };
                service.Show(notice);
                for (var i = 0; i < 20 && !NoticeFocused(window); i++)
                    await Task.Delay(25);
                if (!NoticeFocused(window))
                {
                    service.Dismiss(notice);
                    return ("the notice bar never took focus", false);
                }
                if (key is { } k)
                {
                    if (!window.TestSeamNotificationHost.TestSeamBarKey(notice, k))
                        return ("the notice bar refused the key", false);
                }
                else
                {
                    service.Dismiss(notice);
                }
                break;
            }
            case "rename-dialog":
            {
                // The tab rename dialog, answered with "held" (Enter commits,
                // Escape cancels): the dialog's own close.
                _ = window.TestSeamPromptTabTitle();
                Microsoft.UI.Xaml.Controls.ContentDialog? dialog = null;
                for (var i = 0; i < 40 && dialog is null; i++)
                {
                    await WaitForLowPriorityAsync(window.DispatcherQueue);
                    dialog = OpenDialog(window);
                }
                if (dialog is null) return ("the rename dialog did not open", false);
                dialog.Hide();
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                break;
            }
            case "pane-menu":
            {
                // The pane context menu, dismissed with "held".
                var flyout = window.TestSeamOpenPaneMenu();
                for (var i = 0; i < 40 && !flyout.IsOpen; i++)
                    await WaitForLowPriorityAsync(window.DispatcherQueue);
                if (!flyout.IsOpen) return ("the pane menu did not open", false);
                flyout.Hide();
                await WaitForLowPriorityAsync(window.DispatcherQueue);
                break;
            }
            default:
                return ($"unknown surface '{surface}'", false);
        }
        await WaitForLowPriorityAsync(window.DispatcherQueue);
        return (null, paletteRecovered);
    }

    private static bool NoticeFocused(MainWindow window)
    {
        for (Microsoft.UI.Xaml.DependencyObject? node = window.TestSeamFocusedElement; node is not null;
             node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node))
        {
            if (node is Microsoft.UI.Xaml.Controls.InfoBar) return true;
        }
        return false;
    }

    private static Microsoft.UI.Xaml.Controls.ContentDialog? OpenDialog(MainWindow window)
    {
        if (window.Content?.XamlRoot is not { } root) return null;
        foreach (var popup in Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(root))
        {
            if (popup.Child is Microsoft.UI.Xaml.Controls.ContentDialog dialog) return dialog;
        }
        return null;
    }

    /// <summary>
    /// Every open flyout and what it lists: a menu's items in order, with
    /// their enabled state, or a bare flyout (the colour picker) with none.
    /// </summary>
    private static string MenuJson(MainWindow window, TabManager manager, string op)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            json.WriteStartArray("menus");
            foreach (var popup in OpenFlyoutPopups(window))
            {
                var presenter = FlyoutPresenterOf(popup.Child);
                json.WriteStartObject();
                json.WriteString("kind",
                    presenter is Microsoft.UI.Xaml.Controls.MenuFlyoutPresenter ? "menu" : "flyout");
                json.WriteStartArray("items");
                if (presenter is Microsoft.UI.Xaml.Controls.MenuFlyoutPresenter menu)
                {
                    foreach (var item in menu.Items)
                    {
                        var (text, enabled) = item switch
                        {
                            Microsoft.UI.Xaml.Controls.MenuFlyoutItem mi => (mi.Text, mi.IsEnabled),
                            Microsoft.UI.Xaml.Controls.MenuFlyoutSubItem sub => (sub.Text, sub.IsEnabled),
                            _ => ((string?)null, false),
                        };
                        // Separators carry no text and no action.
                        if (text is null) continue;
                        json.WriteStartObject();
                        json.WriteString("text", text);
                        json.WriteBoolean("enabled", enabled);
                        json.WriteEndObject();
                    }
                }
                json.WriteEndArray();
                json.WriteEndObject();
            }
            json.WriteEndArray();
            WriteState(json, window, manager);
            json.WriteEndObject();
        });

    private static string OkWithState(MainWindow window, TabManager manager, string op)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            WriteState(json, window, manager);
            json.WriteEndObject();
        });

    /// <summary>The one response builder: AOT-safe, reflection-free.</summary>
    private static string ImeStateJson(Ghostty.Controls.TerminalControl terminal, string op) => Json(json =>
    {
        json.WriteStartObject();
        json.WriteBoolean("ok", true);
        json.WriteString("op", op);
        json.WriteBoolean("composing", terminal.TestSeamImeComposing);
        json.WriteBoolean("untracked", terminal.TestSeamImeUntracked);
        json.WriteBoolean("keyConsumed", terminal.TestSeamImeKeyConsumed);
        json.WriteString("sink", terminal.TestSeamImeSink);
        if (terminal.TestSeamImePreedit is { } preedit) json.WriteString("preedit", preedit);
        else json.WriteNull("preedit");
        json.WriteNumber("forwarded", terminal.TestSeamImeForwarded);
        json.WriteNumber("sinkX", terminal.TestSeamImeSinkX);
        json.WriteNumber("sinkY", terminal.TestSeamImeSinkY);
        // A positioned sink is only useful if TSF has it as the focused
        // element; expose both the element's own state and the tree's
        // authoritative keyboard-focus answer.
        json.WriteBoolean("sinkFocused", terminal.TestSeamImeSinkFocused);
        json.WriteBoolean("sinkHasKeyboardFocus", terminal.TestSeamImeSinkHasKeyboardFocus);
        json.WriteEndObject();
    });

    private static string Json(Action<Utf8JsonWriter> write)
    {
        using var stream = new MemoryStream();
        using var json = new Utf8JsonWriter(stream);
        write(json);
        // The writer buffers internally; nothing reaches the stream until
        // this flush. The dispose-time flush is too late for a read.
        json.Flush();
        return Encoding.UTF8.GetString(stream.ToArray());
    }

    /// <summary>
    /// What an exception IS, not merely what it said. Several types that
    /// reach these handlers carry an empty <see cref="Exception.Message"/>
    /// -- XamlParseException among them -- so reporting the message alone
    /// answers a driver with "something threw and I will not say what",
    /// which is the one answer a seam exists to never give. The type name
    /// is a diagnosis on its own; the inner exception is usually the real
    /// one; the top frame says where to look.
    /// </summary>
    private static string Describe(Exception ex)
    {
        var text = new StringBuilder(ex.GetType().Name);
        if (!string.IsNullOrWhiteSpace(ex.Message)) text.Append(": ").Append(ex.Message);
        var fault = Innermost(ex);
        if (!ReferenceEquals(fault, ex))
        {
            text.Append(" <- ").Append(fault.GetType().Name);
            if (!string.IsNullOrWhiteSpace(fault.Message))
            {
                text.Append(": ").Append(fault.Message);
            }
        }
        if (TopFrame(ex) is { } frame) text.Append(" at ").Append(frame);
        return text.ToString();
    }

    /// <summary>
    /// The bottom of the wrapper chain: the exception that actually failed.
    ///
    /// One level of unwrapping is not enough. TargetInvocationException
    /// wrapping AggregateException wrapping the real fault is ordinary here,
    /// and stopping at depth one names a second wrapping site while the
    /// fault stays anonymous -- the thing this reporting exists to avoid.
    /// Bounded, because a cycle is pathological but a hang inside error
    /// reporting is the worst possible place for one.
    /// </summary>
    private static Exception Innermost(Exception ex)
    {
        var current = ex;
        for (var depth = 0; depth < 16 && current.InnerException is { } inner; depth++)
        {
            current = inner;
        }
        return current;
    }

    /// <summary>
    /// The first frame of the stack, preferring the innermost exception's --
    /// a wrapper's top frame is the wrapping site, not the fault. The whole
    /// trace does not survive the response's one-line framing, and the
    /// frame that threw is the one worth the bytes.
    /// </summary>
    private static string? TopFrame(Exception ex)
    {
        var trace = Innermost(ex).StackTrace ?? ex.StackTrace;
        if (string.IsNullOrEmpty(trace)) return null;
        foreach (var line in trace.Split('\n'))
        {
            var trimmed = line.Trim();
            if (trimmed.Length > 0) return trimmed;
        }
        return null;
    }

    private static string Error(string op, string message)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", false);
            json.WriteString("op", op);
            json.WriteString("error", message);
            json.WriteEndObject();
        });

    /// <summary>
    /// The assert surface: manager truth -- order, pin flags, groups and
    /// their collapse bits -- plus the two layout bits the driver needs to
    /// know where the window stands.
    /// </summary>
    private static void WriteState(
        Utf8JsonWriter json, MainWindow window, TabManager manager)
    {
        json.WriteStartObject("state");
        json.WriteBoolean("vertical", window.TestSeamVerticalTabs);
        json.WriteBoolean("switching", window.TestSeamLayoutSwitching);
        // Chrome theme state: what the root and both tab hosts actually
        // resolved to, not what pixels say. A translucent backdrop makes
        // pixel inference read the desktop behind the window, so the state
        // is reported directly.
        json.WriteStartObject("chrome");
        json.WriteString("root", window.TestSeamRootTheme);
        json.WriteString("horizontal", window.TestSeamHorizontalThemeState);
        json.WriteString("vertical", window.TestSeamVerticalThemeState);
        json.WriteString("rootFill", window.TestSeamRootFill);
        json.WriteString("classBrush", window.TestSeamClassBrush);
        if (window.TestSeamDwmDark is { } dwm) json.WriteBoolean("dwmDark", dwm);
        else json.WriteNull("dwmDark");
        json.WriteEndObject();
        json.WriteNumber("active", manager.IndexOf(manager.ActiveTab));
        json.WriteNumber("paneWidth",
            window.TestSeamVerticalStrip?.TestSeamPaneWidth ?? 0);
        json.WriteStartArray("tabs");
        for (int i = 0; i < manager.Tabs.Count; i++)
        {
            var tab = manager.Tabs[i];
            json.WriteStartObject();
            json.WriteNumber("index", i);
            json.WriteString("title", tab.EffectiveTitle);
            json.WriteBoolean("pinned", tab.IsPinned);
            json.WriteBoolean("idle", tab.IsIdle);
            // Per-tab pane memory: the leaf each tab would come back to.
            if (tab.PaneHost is Ghostty.Panes.PaneHost host)
            {
                json.WriteNumber("leaves", host.TestSeamLeafCount);
                json.WriteNumber("activeLeaf", host.TestSeamActiveLeafIndex);
            }
            if (tab.Color != TabColor.None)
                json.WriteString("color", TabColorPalette.LocalizedName(tab.Color));
            if (tab.Group is { } group)
            {
                json.WriteString("group", group.Title);
                json.WriteBoolean("collapsedGroup", group.IsCollapsed);
            }
            json.WriteEndObject();
        }
        json.WriteEndArray();
        json.WriteStartArray("groups");
        foreach (var group in manager.Groups)
        {
            json.WriteStartObject();
            json.WriteString("title", group.Title);
            json.WriteBoolean("collapsed", group.IsCollapsed);
            json.WriteStartArray("members");
            foreach (var member in manager.MembersOf(group))
                json.WriteStringValue(member.EffectiveTitle);
            json.WriteEndArray();
            json.WriteEndObject();
        }
        json.WriteEndArray();
        WritePanes(json, window);
        json.WriteEndObject();
    }

    /// <summary>
    /// The active tab's pane geometry: where the leaves and the active-pane
    /// stroke are RENDERED, in window-root DIPs, plus the scale and the
    /// stroke's colour a capture harness needs to find it in a screenshot.
    /// The rects come off the drawing path, so "the border moved" is an
    /// assertable claim rather than a restatement of the active-leaf field.
    /// </summary>
    private static void WritePanes(Utf8JsonWriter json, MainWindow window)
    {
        var host = window.TestSeamActivePaneHost;
        var focused = window.TestSeamFocusedElement;
        json.WriteStartObject("panes");
        json.WriteNumber("activeLeaf", host.TestSeamActiveLeafIndex);
        // The remembered leaf and the leaf you can type into are two
        // different facts; the seam reports both so a driver can catch the
        // window remembering one and focusing neither.
        json.WriteNumber("focusedLeaf", host.TestSeamFocusedLeafIndex(focused));
        json.WriteString("focusedElement", focused?.GetType().Name ?? "");
        // Its accessible name, which is what tells the search bar's needle
        // box from the IME sink: both are TextBoxes inside the pane.
        json.WriteString("focusedName", focused is null
            ? ""
            : Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(focused));
        json.WriteNumber("scale", window.TestSeamRasterizationScale);
        json.WriteNumber("borderArgb", host.TestSeamActiveBorderArgb);
        WriteRect(json, "border", host.TestSeamActiveBorderRect);
        json.WriteStartArray("leaves");
        foreach (var rect in host.TestSeamLeafRects)
        {
            json.WriteStartObject();
            WriteRectBody(json, rect);
            json.WriteEndObject();
        }
        json.WriteEndArray();
        json.WriteEndObject();
    }

    private static void WriteRect(
        Utf8JsonWriter json, string name, Windows.Foundation.Rect rect)
    {
        json.WriteStartObject(name);
        WriteRectBody(json, rect);
        json.WriteEndObject();
    }

    private static void WriteRectBody(Utf8JsonWriter json, Windows.Foundation.Rect rect)
    {
        json.WriteNumber("x", rect.X);
        json.WriteNumber("y", rect.Y);
        json.WriteNumber("w", rect.Width);
        json.WriteNumber("h", rect.Height);
    }

    /// <summary>
    /// Flatten a surface's cell grid into the viewport text the screen ops
    /// return. The ui-liveness search walks its own row because it looks for
    /// a needle, not the whole viewport.
    /// </summary>
    private static string CellsToViewportText(in CellGrid g)
    {
        var sb = new System.Text.StringBuilder((g.Rows + 1) * g.Cols);
        for (var y = 0; y < g.Rows; y++)
        {
            for (var x = 0; x < g.Cols; x++)
            {
                var cp = g.Cells[y * g.Cols + x].Codepoint;
                sb.Append(cp == 0 ? ' ' : (char)cp);
            }
            sb.Append('\n');
        }
        return sb.ToString();
    }

    // ---- argument readers --------------------------------------------

    private static string? ArgString(JsonElement args, string name)
        => args.ValueKind == JsonValueKind.Object
           && args.TryGetProperty(name, out var value)
           && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    private static int ArgInt(JsonElement args, string name, int fallback)
        => args.ValueKind == JsonValueKind.Object
           && args.TryGetProperty(name, out var value)
           && value.ValueKind == JsonValueKind.Number
            ? value.GetInt32()
            : fallback;

    private static bool ArgBool(JsonElement args, string name, bool fallback)
        => args.ValueKind == JsonValueKind.Object
           && args.TryGetProperty(name, out var value)
           && value.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? value.GetBoolean()
            : fallback;

    private static List<string> ArgStrings(JsonElement args, string name)
    {
        var result = new List<string>();
        if (args.ValueKind == JsonValueKind.Object
            && args.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in value.EnumerateArray())
                if (item.ValueKind == JsonValueKind.String)
                    result.Add(item.GetString()!);
        }
        return result;
    }

    private static List<int> ArgInts(JsonElement args, string name)
    {
        var result = new List<int>();
        if (args.ValueKind == JsonValueKind.Object
            && args.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in value.EnumerateArray())
                if (item.ValueKind == JsonValueKind.Number)
                    result.Add(item.GetInt32());
        }
        return result;
    }

    /// <summary>
    /// The palette's own name table rather than Enum.TryParse: the seam
    /// speaks the vocabulary the colour menu shows a user, and it stays
    /// reflection-free for the AOT build.
    /// </summary>
    private static TabColor? ParseTabColor(string name)
    {
        foreach (var row in TabColorPalette.PaletteRows)
            foreach (var candidate in row)
                if (string.Equals(TabColorPalette.LocalizedName(candidate), name,
                        StringComparison.OrdinalIgnoreCase))
                    return candidate;
        return null;
    }

    private static TabModel? TabAt(TabManager manager, int index)
        => index >= 0 && index < manager.Tabs.Count ? manager.Tabs[index] : null;

    /// <summary>
    /// The spec a tab's icon VM currently names, flattened to one token so a
    /// driver can assert two shells differ without knowing the record shapes.
    /// </summary>
    private static string IconKey(Ghostty.Core.Profiles.IconSpec spec) => spec switch
    {
        Ghostty.Core.Profiles.IconSpec.BundledKey b => "bundled:" + b.Key,
        Ghostty.Core.Profiles.IconSpec.BrandKey b => "brand:" + b.Key,
        Ghostty.Core.Profiles.IconSpec.Mdl2Token m => "mdl2:" + m.CodePoint,
        Ghostty.Core.Profiles.IconSpec.Path p => "path:" + p.FilePath,
        Ghostty.Core.Profiles.IconSpec.AutoForExe e => "exe:" + e.ExePath,
        Ghostty.Core.Profiles.IconSpec.AutoForWslDistro w => "wsl:" + w.DistroName,
        _ => "unknown",
    };

    /// <summary>
    /// What the nav item is actually wearing. "image" only when the element
    /// carries a decoded source: an ImageIcon whose bytes never resolved
    /// renders empty, and a driver asserting "the icon is present" has to be
    /// able to tell those apart.
    /// </summary>
    private static string RenderedIcon(Microsoft.UI.Xaml.Controls.IconElement? icon) => icon switch
    {
        Microsoft.UI.Xaml.Controls.ImageIcon { Source: not null } => "image",
        Microsoft.UI.Xaml.Controls.ImageIcon => "image-empty",
        Microsoft.UI.Xaml.Controls.FontIcon f => "glyph:" + f.Glyph,
        null => "none",
        _ => icon.GetType().Name,
    };

    /// <summary>
    /// Waits, up to 5 s, until the palette's theme list has nothing left in
    /// flight: no filter waiting for typing to pause, and no preview waiting
    /// for its apply. False when it did not settle in time.
    /// </summary>
    private static async Task<bool> WaitForPaletteSettledAsync(MainWindow window)
    {
        var deadline = Environment.TickCount64 + 5_000;
        while (Environment.TickCount64 < deadline)
        {
            var filtering = window.TestSeamPaletteVm is { IsThemeFilterPending: true };
            var previewing = window.TestSeamThemeBrowse is { HasPendingPreview: true };
            if (!filtering && !previewing) return true;
            await Task.Delay(15);
        }
        return false;
    }

    /// <summary>
    /// The contract both focus acks hold: the target IS the active leaf and
    /// STAYS it across consecutive drained low-priority turns. A single
    /// check passes while a queued steal (the splice's focus restoration,
    /// a creation-time AutoFocus, a timer-driven GotFocus) is still in
    /// flight, so only a streak of clean turns proves the queue is empty
    /// of steals.
    /// </summary>
    private static async Task<bool> HoldActiveAsync(
        Panes.PaneHost host, Core.Panes.LeafPane target, DispatcherQueue queue)
    {
        var stable = 0;
        for (var attempt = 0; attempt < 10 && stable < 3; attempt++)
        {
            await WaitForLowPriorityAsync(queue);
            if (host.ActiveLeaf != target)
            {
                host.TestSeamMakeActive(target);
                stable = 0;
            }
            else
            {
                stable++;
            }
        }
        return stable >= 3;
    }

    /// <summary>One pane's answers, one row per live leaf.</summary>
    private sealed class UiLivenessRow
    {
        public required int Leaf;
        public required bool SurfaceLive;
        public required bool VisibleAll;
        public required double CompositeOpacity;
        public required double Width;
        public required double Height;
        public required bool HitSelf;
        public required bool Echoed;
        public required bool EchoRetried;
        public required double EchoMs;
    }

    /// <summary>
    /// Walks of this op that have already failed a pane's echo: the pane
    /// stays a finding on later walks without re-costing each one the full
    /// echo budget, because the seam serves ops one at a time and an
    /// oracle that stalls behind a dead pane is itself a defect. A pane
    /// that echoes again clears itself. Keyed by leaf index, positional in
    /// <c>PaneTree.Leaves</c> order: a remembered index naming a different
    /// pane after a split or close only ever shortens that pane's probe.
    /// </summary>
    private static readonly HashSet<int> _uiLivenessDeadEcho = new();

    /// <summary>
    /// The uniqueness behind every echo marker this op sends: a marker
    /// unique per pane per walk, so a stale echo from an earlier walk can
    /// never answer for this one.
    /// </summary>
    private static long _uiLivenessStamp;

    /// <summary>
    /// The walk behind the ui-liveness op: per live pane the composite
    /// visibility and opacity through EVERY visual ancestor, the pane's own
    /// size, a hit-test over its own slot resolving its own subtree, and a
    /// typed-input echo round trip through the shell's real in-process
    /// input path; beside the rows, the dispatcher's own round trip and
    /// the presentation clock's tick count over the walk's whole window.
    ///
    /// The echo arm is conditional on the cheap arms: a pane that already
    /// failed its surface, hit, visibility, opacity or size is dead on
    /// those arms' evidence, and paying it the echo budget as well would
    /// only slow the red. A pane remembered dead from an earlier walk is
    /// re-probed at a shorter budget instead, and clears itself if the
    /// input path came back.
    /// </summary>
    private static async Task<string> UiLivenessJsonAsync(
        MainWindow window, string op, Panes.PaneHost host,
        IReadOnlyList<Core.Panes.LeafPane> leaves, double? seeded)
    {
        // The dispatcher arm: one Low-priority round trip, the same pump
        // every seam op rides, timed. A judge holds this against a budget
        // of its own; what the measurement owes is that it is of the
        // dispatcher the ops themselves wait on.
        var dispatcherSw = System.Diagnostics.Stopwatch.StartNew();
        await WaitForLowPriorityAsync(window.DispatcherQueue);
        dispatcherSw.Stop();
        var dispatcherTurnMs = dispatcherSw.Elapsed.TotalMilliseconds;

        // The presentation clock over the walk, as evidence: an idle pane
        // renders through its own swap chain, so the composition clock
        // legitimately stands still between animations. Subscribed for the
        // walk and retired in the finally, because the event is static and
        // a leak here would pin a closed window's handler forever.
        var frames = 0;
        void OnUiLivenessFrame(object sender, object e) => frames++;
        Microsoft.UI.Xaml.Media.CompositionTarget.Rendering += OnUiLivenessFrame;

        var stamp = _uiLivenessStamp++;
        var rows = new List<UiLivenessRow>();
        try
        {
            for (var i = 0; i < leaves.Count; i++)
            {
                var terminal = leaves[i].Terminal();
                var surfaceLive = terminal.TestSeamHasSurface;

                // The composite arm: the product of every Opacity between
                // the pane and the top of the visual tree, and Visible
                // through every ancestor. The pane's own Opacity of 1 says
                // nothing about what the eye gets when an ancestor above it
                // is at partial opacity -- the shape a leaked fade or a
                // half-applied cover leaves behind.
                var visibleAll = terminal.Visibility
                    == Microsoft.UI.Xaml.Visibility.Visible;
                var composite = terminal.Opacity;
                for (var node = (Microsoft.UI.Xaml.DependencyObject)terminal;
                    Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node) is { } parent;
                    node = parent)
                {
                    if (parent is Microsoft.UI.Xaml.FrameworkElement parentFe)
                    {
                        composite *= parentFe.Opacity;
                        if (parentFe.Visibility != Microsoft.UI.Xaml.Visibility.Visible)
                        {
                            visibleAll = false;
                        }
                    }
                }

                // The hit arm: the centre of the pane's own slot through the
                // real hit-test, resolved to THIS pane's terminal subtree.
                // The centre, not a corner -- a corner can sit on a
                // neighbour's splitter while the pane's own slot is dead.
                // Carries a bounded retry: a tree that just rebuilt (a
                // split, a restore) can legitimately sit a few frames from
                // its arrange, and a transitional miss is not the dead hit
                // region this arm exists to catch.
                var hitSelf = false;
                for (var hitAttempt = 0; hitAttempt < 5 && !hitSelf; hitAttempt++)
                {
                    var rects = host.TestSeamLeafRects;
                    if (i < rects.Count)
                    {
                        var rect = rects[i];
                        if (rect.Width > 1 && rect.Height > 1)
                        {
                            var center = new Windows.Foundation.Point(
                                rect.X + rect.Width / 2, rect.Y + rect.Height / 2);
                            foreach (var hit in Microsoft.UI.Xaml.Media.VisualTreeHelper
                                         .FindElementsInHostCoordinates(center, host))
                            {
                                for (var node = (Microsoft.UI.Xaml.DependencyObject?)hit;
                                    node is not null && !hitSelf;
                                    node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node))
                                {
                                    if (ReferenceEquals(node, terminal))
                                    {
                                        hitSelf = true;
                                    }
                                }

                                if (hitSelf)
                                {
                                    break;
                                }
                            }
                        }
                    }

                    if (!hitSelf && hitAttempt < 4)
                    {
                        await WaitForLowPriorityAsync(window.DispatcherQueue);
                    }
                }

                // The echo arm: a marker unique to this pane and this walk,
                // typed through the shell's real input path and read back
                // out of the cell grid. A first send can be swallowed by a
                // focus transition, so one re-send happens before the path
                // is called dead -- "swallowed once" and "dead" are
                // different findings, and echoRetried carries the swallow
                // as evidence.
                var marker = $"ZL{i}x{stamp}";
                var echoKnown = _uiLivenessDeadEcho.Contains(i);
                var echoed = false;
                var echoRetried = false;
                var echoMs = 0.0;
                if (echoKnown)
                {
                    // Remembered dead: re-probe at the short budget. A pane
                    // whose input path came back clears itself here.
                    if (surfaceLive && terminal.TestSeamSendText(marker))
                    {
                        var probeBy = DateTime.UtcNow.AddMilliseconds(600);
                        while (DateTime.UtcNow < probeBy)
                        {
                            await WaitForLowPriorityAsync(window.DispatcherQueue);
                            if (UiLivenessSurfaceTextContains(terminal, marker))
                            {
                                echoed = true;
                                break;
                            }
                        }
                    }

                    if (echoed)
                    {
                        _uiLivenessDeadEcho.Remove(i);
                    }
                }
                else if (surfaceLive
                    && hitSelf
                    && visibleAll
                    && Math.Abs(composite - 1.0) <= 0.001
                    && terminal.ActualWidth > 0
                    && terminal.ActualHeight > 0
                    && terminal.TestSeamSendText(marker))
                {
                    var echoSw = System.Diagnostics.Stopwatch.StartNew();
                    var echoBy = DateTime.UtcNow.AddMilliseconds(1500);
                    while (DateTime.UtcNow < echoBy)
                    {
                        await WaitForLowPriorityAsync(window.DispatcherQueue);
                        if (UiLivenessSurfaceTextContains(terminal, marker))
                        {
                            echoed = true;
                            break;
                        }
                    }

                    if (!echoed)
                    {
                        echoRetried = true;
                        var retryMarker = marker + "r";
                        _ = terminal.TestSeamSendText(retryMarker);
                        echoBy = DateTime.UtcNow.AddMilliseconds(1500);
                        while (DateTime.UtcNow < echoBy)
                        {
                            await WaitForLowPriorityAsync(window.DispatcherQueue);
                            if (UiLivenessSurfaceTextContains(terminal, retryMarker))
                            {
                                echoed = true;
                                break;
                            }
                        }
                    }

                    echoSw.Stop();
                    echoMs = echoSw.Elapsed.TotalMilliseconds;
                    if (!echoed)
                    {
                        _uiLivenessDeadEcho.Add(i);
                    }
                }

                rows.Add(new UiLivenessRow
                {
                    Leaf = i,
                    SurfaceLive = surfaceLive,
                    VisibleAll = visibleAll,
                    CompositeOpacity = composite,
                    Width = terminal.ActualWidth,
                    Height = terminal.ActualHeight,
                    HitSelf = hitSelf,
                    Echoed = echoed,
                    EchoRetried = echoRetried,
                    EchoMs = echoMs,
                });
            }
        }
        finally
        {
            Microsoft.UI.Xaml.Media.CompositionTarget.Rendering -= OnUiLivenessFrame;
        }

        return Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            json.WriteNumber("dispatcherTurnMs",
                Math.Round(dispatcherTurnMs, 1));
            json.WriteNumber("framesTicked", frames);
            json.WriteNumber("paneCount", rows.Count);
            if (seeded is { } seededOpacity)
            {
                json.WriteNumber("seededAncestorOpacity", seededOpacity);
            }

            json.WriteStartArray("panes");
            foreach (var row in rows)
            {
                json.WriteStartObject();
                json.WriteNumber("leaf", row.Leaf);
                json.WriteBoolean("surfaceLive", row.SurfaceLive);
                json.WriteBoolean("visibleAll", row.VisibleAll);
                json.WriteNumber("compositeOpacity",
                    Math.Round(row.CompositeOpacity, 3));
                json.WriteNumber("width", Math.Round(row.Width, 1));
                json.WriteNumber("height", Math.Round(row.Height, 1));
                json.WriteBoolean("hitSelf", row.HitSelf);
                json.WriteBoolean("echoed", row.Echoed);
                json.WriteBoolean("echoRetried", row.EchoRetried);
                json.WriteNumber("echoMs", Math.Round(row.EchoMs, 1));
                json.WriteEndObject();
            }

            json.WriteEndArray();
            json.WriteEndObject();
        });
    }

    /// <summary>
    /// Whether the pane's cell grid carries <paramref name="marker"/> on any
    /// one row: the readback half of the echo arm. libghostty's own view of
    /// the screen, the same read screen-text serves, so an echo that never
    /// landed in the grid cannot be hidden by anything the pane draws over
    /// it.
    /// </summary>
    private static bool UiLivenessSurfaceTextContains(
        Controls.TerminalControl terminal, string marker)
    {
        if (terminal.SurfaceHandle == IntPtr.Zero)
        {
            return false;
        }

        var grid = Interop.NativeMethods.SurfaceReadCells(
            new Interop.GhosttySurface(terminal.SurfaceHandle));
        if (grid is null)
        {
            return false;
        }

        var g = grid.Value;
        var sb = new System.Text.StringBuilder(g.Cols + 1);
        for (var y = 0; y < g.Rows; y++)
        {
            sb.Clear();
            for (var x = 0; x < g.Cols; x++)
            {
                var cp = g.Cells[y * g.Cols + x].Codepoint;
                sb.Append(cp == 0 ? ' ' : (char)cp);
            }

            if (sb.ToString().Contains(marker, StringComparison.Ordinal))
            {
                return true;
            }
        }

        return false;
    }
#endif

    // ---- outside the build gate ---------------------------------------
    //
    // The strip's own drag walkers call this, and they are ordinary internal
    // methods on VerticalTabStrip rather than seam code. Guarding it with the
    // rest would take the strip down with it in a build that has no seam, so
    // this one handoff stays. It opens nothing: a dispatcher hop no caller
    // outside this process can reach.

    /// <summary>
    /// A handoff one priority below the strip's Normal-priority drag tick:
    /// when the awaited task completes, everything the last synthetic move
    /// scheduled -- crossings included -- has already run. This is what
    /// makes a seam drag deterministic without sleeps.
    /// </summary>
    internal static Task WaitForLowPriorityAsync(DispatcherQueue queue)
    {
        var done = new TaskCompletionSource(
            TaskCreationOptions.RunContinuationsAsynchronously);
        if (!queue.TryEnqueue(DispatcherQueuePriority.Low, () => done.SetResult()))
            done.SetException(new InvalidOperationException("dispatcher unavailable"));
        return done.Task;
    }
}

/// <summary>
/// What one seam drag reports back: whether the engine landed the row where
/// the driver aimed, and the manager order it left behind.
/// </summary>
internal sealed class TestSeamDragOutcome
{
    public bool Ok = true;
    public string? Error;
    public int Landed = -1;
    public bool Pinned;
    // The join gesture's own two fields, absent from the response for
    // every other drag op: nullable rather than defaulted, so a driver
    // cannot read "not armed, no group" off a gesture that was never
    // asked the question.
    public bool? Armed;
    public string? Group;
    public long CommitMs = -1;
    public long ReleaseMs = -1;
    public List<string> Order = new();

    public TestSeamDragOutcome Fail(string reason)
    {
        Ok = false;
        Error = reason;
        return this;
    }
}

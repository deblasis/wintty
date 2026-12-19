#if TESTSEAM
using System.Threading.Tasks;

namespace Ghostty.Testing;

/// <summary>
/// The notification family: the toast observer's channel identity and
/// recorded log, a control notification sent through the app's real sink,
/// and the app's active in-window notices. notification-info and
/// notification-log are read-only observers; notification-control has an
/// outward effect and sits behind the input opt-in.
/// </summary>
internal static class TestSeamNotificationOps
{
    internal static void Register(TestSeamOpRegistry registry, bool inputAllowed)
    {
        var handlers = new Handlers(inputAllowed);
        registry.Register("notification-control", false, handlers.Control);
        registry.Register("notification-info", true, handlers.Info);
        registry.Register("notification-log", true, handlers.Log);
        registry.Register("notices", false, handlers.Notices);
    }

    private sealed class Handlers(bool inputAllowed)
    {
        internal Task<string> Info(TestSeamRequest request)
        {
            // Read-only channel identity: the collector compares this digest with the token its
            // inherited terminal environment carries, so two different seam channels cannot be
            // mistaken for the same notification observer.
            if (!Ghostty.Notifications.ToastObservation.Enabled)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "the notification observer is not enabled"));
            }
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteString("tokenDigest", TestSeam.TokenDigest);
            }));
        }

        internal Task<string> Log(TestSeamRequest request)
        {
            // Read-only: every toast attempt after `afterId`, split into accepted deliveries and
            // failed attempts, so the collector's fixture can decide the row from app evidence.
            if (!Ghostty.Notifications.ToastObservation.Enabled)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "the notification observer is not enabled"));
            }
            var afterId = request.Int("afterId", 0);
            if (afterId < 0)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "afterId must be non-negative"));
            }
            var snapshot = Ghostty.Notifications.ToastObservation.Read(afterId);
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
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
            }));
        }

        internal Task<string> Control(TestSeamRequest request)
        {
            // Sends a control notification through the app's real WinAppSDK toast sink, so the
            // observer is proven able to see the same path the target OSC takes. Outward effect,
            // so behind the input opt-in like the other mutating seam ops.
            if (!inputAllowed)
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op,
                    $"notification-control is off; set {TestSeam.InputEnvVar}=1 to arm it"));
            }
            var title = request.String("title") ?? "";
            var body = request.String("body");
            if (string.IsNullOrEmpty(body))
            {
                return Task.FromResult(TestSeamResponse.Error(
                    request.Op, "notification-control needs a non-empty body"));
            }
            var surfaceKey = request.String("surfaceKey") ?? "";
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
                return Task.FromResult(TestSeamResponse.Error(request.Op, reason));
            }
            var id = after.Entries[after.Entries.Count - 1].Id;
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
                json.WriteNumber("id", id);
            }));
        }

        internal Task<string> Notices(TestSeamRequest request)
        {
            // The app's active in-window notices, one entry per banner,
            // keyed the way the features key them. This is how a
            // harness asserts the missing-config notice (a concluded
            // config-file deletion's banner) without a screen to look
            // at.
            return Task.FromResult(TestSeamResponse.Ok(request.Op, json =>
            {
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
            }));
        }
    }
}
#endif

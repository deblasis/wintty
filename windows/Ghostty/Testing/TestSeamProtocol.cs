#if TESTSEAM
using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

namespace Ghostty.Testing;

/// <summary>
/// One parsed request: the op name and the JSON object that carried it.
/// The argument readers keep the payload's missing/wrong-type behaviour
/// identical across every handler.
/// </summary>
internal readonly record struct TestSeamRequest(string Op, JsonElement Args)
{
    internal string? String(string name) => TestSeamArgs.String(Args, name);

    internal int Int(string name, int fallback) => TestSeamArgs.Int(Args, name, fallback);

    internal bool Bool(string name, bool fallback) => TestSeamArgs.Bool(Args, name, fallback);

    internal List<string> Strings(string name) => TestSeamArgs.Strings(Args, name);

    internal List<int> Ints(string name) => TestSeamArgs.Ints(Args, name);
}

/// <summary>The typed readers behind <see cref="TestSeamRequest"/>.</summary>
internal static class TestSeamArgs
{
    internal static string? String(JsonElement args, string name)
        => args.ValueKind == JsonValueKind.Object
           && args.TryGetProperty(name, out var value)
           && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    internal static int Int(JsonElement args, string name, int fallback)
        => args.ValueKind == JsonValueKind.Object
           && args.TryGetProperty(name, out var value)
           && value.ValueKind == JsonValueKind.Number
            ? value.GetInt32()
            : fallback;

    internal static bool Bool(JsonElement args, string name, bool fallback)
        => args.ValueKind == JsonValueKind.Object
           && args.TryGetProperty(name, out var value)
           && value.ValueKind is JsonValueKind.True or JsonValueKind.False
            ? value.GetBoolean()
            : fallback;

    internal static List<string> Strings(JsonElement args, string name)
    {
        var result = new List<string>();
        if (args.ValueKind == JsonValueKind.Object
            && args.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in value.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.String)
                {
                    result.Add(item.GetString()!);
                }
            }
        }
        return result;
    }

    internal static List<int> Ints(JsonElement args, string name)
    {
        var result = new List<int>();
        if (args.ValueKind == JsonValueKind.Object
            && args.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in value.EnumerateArray())
            {
                if (item.ValueKind == JsonValueKind.Number)
                {
                    result.Add(item.GetInt32());
                }
            }
        }
        return result;
    }
}

/// <summary>
/// The seam's one-line JSON response builders: AOT-safe and reflection-free.
/// </summary>
internal static class TestSeamResponse
{
    internal static string Json(Action<Utf8JsonWriter> write)
    {
        using var stream = new MemoryStream();
        using var json = new Utf8JsonWriter(stream);
        write(json);
        // The writer buffers internally; nothing reaches the stream until
        // this flush. The dispose-time flush is too late for a read.
        json.Flush();
        return Encoding.UTF8.GetString(stream.GetBuffer(), 0, (int)stream.Length);
    }

    internal static string Ok(string op, Action<Utf8JsonWriter>? fields = null)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", true);
            json.WriteString("op", op);
            fields?.Invoke(json);
            json.WriteEndObject();
        });

    internal static string Error(string op, string message)
        => Json(json =>
        {
            json.WriteStartObject();
            json.WriteBoolean("ok", false);
            json.WriteString("op", op);
            json.WriteString("error", message);
            json.WriteEndObject();
        });
}

internal delegate Task<string> TestSeamOpHandler(TestSeamRequest request);

internal sealed record TestSeamOperation(
    string Name,
    bool Observer,
    TestSeamOpHandler Handler);

/// <summary>
/// The op table: exact names, observer metadata and one handler each.
/// Registration is rejected on a duplicate name rather than replacing it,
/// so two modules cannot silently take over the same wire op.
/// </summary>
internal sealed class TestSeamOpRegistry
{
    private readonly Dictionary<string, TestSeamOperation> _operations =
        new(StringComparer.Ordinal);

    internal int Count => _operations.Count;

    internal IEnumerable<TestSeamOperation> Operations => _operations.Values;

    internal void Register(string name, bool observer, TestSeamOpHandler handler)
    {
        if (string.IsNullOrEmpty(name))
        {
            throw new ArgumentException("op name must not be empty", nameof(name));
        }
        ArgumentNullException.ThrowIfNull(handler);
        if (!_operations.TryAdd(name, new TestSeamOperation(name, observer, handler)))
        {
            throw new InvalidOperationException($"op '{name}' is already registered");
        }
    }

    internal bool TryGet(string name, out TestSeamOperation operation)
    {
        if (_operations.TryGetValue(name, out var found))
        {
            operation = found;
            return true;
        }
        operation = null!;
        return false;
    }
}

/// <summary>
/// A validated request plus the JSON document that owns its argument element.
/// The caller disposes the document once it is finished with the request.
/// IDisposable is deliberately not implemented: under the WinUI project that
/// interface is WinRT-projected and CsWinRT1028 refuses a non-partial type.
/// </summary>
internal sealed class TestSeamParsedRequest
{
    internal JsonDocument Document { get; }

    internal TestSeamRequest Request { get; }

    internal TestSeamParsedRequest(JsonDocument document, TestSeamRequest request)
    {
        Document = document;
        Request = request;
    }
}

/// <summary>
/// Parses the wire request, resolves the op in the registry and hands the
/// operation to the caller's executor. No UI or pipe types are involved.
/// </summary>
internal static class TestSeamDispatcher
{
    internal static bool TryParse(
        string line,
        out TestSeamParsedRequest? parsed,
        out string? error)
    {
        parsed = null;
        error = null;

        JsonDocument document;
        try
        {
            document = JsonDocument.Parse(line);
        }
        catch (JsonException ex)
        {
            error = TestSeamResponse.Error("parse", $"request is not JSON: {ex.Message}");
            return false;
        }

        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object
            || !root.TryGetProperty("op", out var op)
            || op.ValueKind != JsonValueKind.String)
        {
            document.Dispose();
            error = TestSeamResponse.Error("parse", "request needs a string 'op'");
            return false;
        }

        parsed = new TestSeamParsedRequest(
            document,
            new TestSeamRequest(op.GetString()!, root));
        return true;
    }

    internal static async Task<string> DispatchAsync(
        TestSeamParsedRequest parsed,
        TestSeamOpRegistry registry,
        Func<TestSeamOperation, TestSeamRequest, Task<string>> execute)
    {
        var request = parsed.Request;
        if (!registry.TryGet(request.Op, out var operation))
        {
            return TestSeamResponse.Error(request.Op, $"unknown op '{request.Op}'");
        }
        return await execute(operation, request);
    }

    internal static async Task<string> ExecuteAsync(
        string line,
        TestSeamOpRegistry registry,
        Func<TestSeamOperation, TestSeamRequest, Task<string>> execute)
    {
        if (!TryParse(line, out var parsed, out var error))
        {
            return error!;
        }
        using (parsed!.Document)
        {
            return await DispatchAsync(parsed, registry, execute);
        }
    }
}
#endif

using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Nodes;
using Grn.Gateway.Data;
using Microsoft.Extensions.Options;

namespace Grn.Gateway.Extraction;

public sealed record ReadRequest(string ImagePath, string ContentType, string? DeviceText, ParseOptions Options);

public sealed record ReadResult(ReaderStatus Status, string Source, ParsedExpiry? Reading, string? RawText, string? Error);

/// <summary>Reads the expiry date for one carton photo on the server.</summary>
public interface IExpiryReader
{
    string Name { get; }
    Task<ReadResult> ReadAsync(ReadRequest request, CancellationToken ct);
}

/// <summary>
/// No image model: parses the OCR text the phone sent with the photo using the server's rules and the supplier's
/// template. Gives an independent check of how the phone interpreted the text, and lets the whole flow run
/// without an API key during development.
/// </summary>
public sealed class DeviceTextReader : IExpiryReader
{
    public string Name => "DeviceText";

    public Task<ReadResult> ReadAsync(ReadRequest request, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(request.DeviceText))
            return Task.FromResult(new ReadResult(ReaderStatus.NotFound, Name, null, null,
                "The phone sent no text and no image reader is configured on the server."));

        var reading = ExpiryParser.Parse(request.DeviceText, request.Options);
        var status = reading.ExpiryDate is null ? ReaderStatus.NotFound : ReaderStatus.Read;
        return Task.FromResult(new ReadResult(status, Name, reading, request.DeviceText, null));
    }
}

/// <summary>
/// Reads the photo with a Claude vision model. The model is forced to answer through a tool so the reply is
/// always structured JSON; its transcription is then run through <see cref="ExpiryParser"/> as a cross-check.
/// </summary>
public sealed class AnthropicExpiryReader(HttpClient http, IOptions<AnthropicOptions> options, ILogger<AnthropicExpiryReader> log)
    : IExpiryReader
{
    // The API limit for one image. Phones should resize to about 1600 px on the long edge (well under this).
    public const long MaxImageBytes = 5 * 1024 * 1024;
    private const string ToolName = "report_expiry";

    public string Name => "Anthropic";

    public async Task<ReadResult> ReadAsync(ReadRequest request, CancellationToken ct)
    {
        var o = options.Value;
        if (string.IsNullOrWhiteSpace(o.ApiKey))
            return new ReadResult(ReaderStatus.Unavailable, Name, null, null, "Anthropic:ApiKey is not configured.");

        var bytes = await File.ReadAllBytesAsync(request.ImagePath, ct);
        if (bytes.Length > MaxImageBytes)
            return new ReadResult(ReaderStatus.Failed, Name, null, null,
                "The photo is larger than 5 MB; the app should resize photos to about 1600 px on the long edge.");

        using var message = new HttpRequestMessage(HttpMethod.Post, "v1/messages")
        {
            Content = JsonContent.Create(BuildBody(o, request, Convert.ToBase64String(bytes)))
        };
        message.Headers.Add("x-api-key", o.ApiKey);
        message.Headers.Add("anthropic-version", "2023-06-01");

        HttpResponseMessage response;
        try
        {
            response = await http.SendAsync(message, ct);
        }
        catch (HttpRequestException ex)
        {
            return new ReadResult(ReaderStatus.Unavailable, Name, null, null, $"Anthropic API unreachable: {ex.Message}");
        }
        catch (TaskCanceledException) when (!ct.IsCancellationRequested)
        {
            return new ReadResult(ReaderStatus.Unavailable, Name, null, null, "Anthropic API timed out.");
        }

        using (response)
        {
            var body = await response.Content.ReadAsStringAsync(ct);
            var code = (int)response.StatusCode;
            if (!response.IsSuccessStatusCode)
            {
                var detail = Truncate(body, 300);
                log.LogWarning("Anthropic API returned {Status}: {Body}", code, detail);
                var transient = code >= 500 || code is 408 or 429;
                return new ReadResult(transient ? ReaderStatus.Unavailable : ReaderStatus.Failed, Name, null, null,
                    $"Anthropic API returned {code}: {detail}");
            }

            JsonNode? input;
            try
            {
                input = JsonNode.Parse(body)?["content"]?.AsArray()
                    .FirstOrDefault(c => c?["type"]?.GetValue<string>() == "tool_use")?["input"];
            }
            catch (JsonException ex)
            {
                return new ReadResult(ReaderStatus.Failed, Name, null, null, $"Unreadable model response: {ex.Message}");
            }

            if (input is null)
                return new ReadResult(ReaderStatus.Failed, Name, null, null, "The model did not return a structured answer.");

            return Interpret(input, request.Options, Name);
        }
    }

    /// <summary>Combines the model's answer with the parser's reading of the model's own transcription.</summary>
    internal static ReadResult Interpret(JsonNode input, ParseOptions parseOptions, string source)
    {
        var printed = input["printed_text"]?.GetValue<string>() ?? "";
        var modelExpiry = TryDate(input["expiry_date"]);
        var modelMfg = TryDate(input["manufacture_date"]);
        var modelConfidence = Math.Clamp(input["confidence"]?.GetValue<double>() ?? 0.5, 0, 1);
        var monthOnly = input["expiry_precision"]?.GetValue<string>() == "month";
        var modelNotes = input["notes"]?.GetValue<string>();

        var parsed = ExpiryParser.Parse(printed, parseOptions);
        var notes = parsed.Notes.ToList();
        if (!string.IsNullOrWhiteSpace(modelNotes)) notes.Add($"Model: {modelNotes}");

        ParsedExpiry reading;
        if (modelExpiry is not null)
        {
            double confidence;
            var origin = ExpiryOrigin.Printed;
            if (parsed.ExpiryDate == modelExpiry)
            {
                confidence = Math.Max(modelConfidence, parsed.Confidence);
                origin = parsed.Origin ?? ExpiryOrigin.Printed;
            }
            else if (parsed.ExpiryDate is null)
            {
                confidence = modelConfidence * 0.9;
                notes.Add("The text parser could not confirm the model's date.");
            }
            else
            {
                confidence = Math.Min(modelConfidence, 0.5);
                notes.Add($"The text parser read {parsed.ExpiryDate:yyyy-MM-dd} instead of the model's {modelExpiry:yyyy-MM-dd}.");
            }

            reading = parsed with
            {
                ExpiryDate = modelExpiry,
                Precision = monthOnly ? DatePrecision.Month : DatePrecision.Day,
                Origin = origin,
                ManufactureDate = modelMfg ?? parsed.ManufactureDate,
                Confidence = Math.Round(confidence, 2),
                Notes = notes
            };
        }
        else
        {
            // The model found no expiry; the parser may still derive one from a manufacture date and shelf life.
            reading = parsed with
            {
                ManufactureDate = modelMfg ?? parsed.ManufactureDate,
                Confidence = Math.Round(parsed.Confidence * 0.8, 2),
                Notes = notes
            };
        }

        var status = reading.ExpiryDate is null ? ReaderStatus.NotFound : ReaderStatus.Read;
        return new ReadResult(status, source, reading, printed, null);
    }

    internal static JsonObject BuildBody(AnthropicOptions o, ReadRequest request, string base64Image)
    {
        var order = request.Options.Order switch
        {
            DateOrder.MDY => "month first (MM/DD/YY)",
            DateOrder.YMD => "year first (YY/MM/DD)",
            _ => "day first (DD/MM/YY)"
        };
        var orderLine = request.Options.OrderKnown
            ? $"This supplier prints numeric dates {order}."
            : $"The supplier's date format is unknown; assume {order} unless the label says otherwise, and lower your confidence when day and month could be swapped.";

        var prompt = $"""
            This photo shows a carton arriving at a warehouse. Find the expiry date printed on it
            (labels such as EXP, BEST BEFORE, BB, USE BY, TARIKH LUPUT, or انتهاء).
            {orderLine}
            Rules:
            - Transcribe every printed date and its label exactly as printed into printed_text, one per line.
            - Return dates as YYYY-MM-DD. If only month and year are printed, return the last day of that month and set expiry_precision to "month".
            - Do not calculate an expiry date from the manufacture date; return null instead.
            - If the date is not legible, return null. Never guess.
            """;

        var tool = new JsonObject
        {
            ["name"] = ToolName,
            ["description"] = "Report the dates printed on the carton.",
            ["input_schema"] = new JsonObject
            {
                ["type"] = "object",
                ["properties"] = new JsonObject
                {
                    ["printed_text"] = new JsonObject { ["type"] = "string", ["description"] = "Each printed date with its label, exactly as printed, one per line." },
                    ["expiry_date"] = new JsonObject { ["type"] = new JsonArray("string", "null"), ["description"] = "YYYY-MM-DD, or null if no legible expiry date." },
                    ["expiry_precision"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("day", "month") },
                    ["manufacture_date"] = new JsonObject { ["type"] = new JsonArray("string", "null"), ["description"] = "YYYY-MM-DD, or null." },
                    ["confidence"] = new JsonObject { ["type"] = "number", ["minimum"] = 0, ["maximum"] = 1 },
                    ["notes"] = new JsonObject { ["type"] = "string", ["description"] = "Anything unclear, e.g. smudged digits or two candidate dates." }
                },
                ["required"] = new JsonArray("printed_text", "expiry_date", "manufacture_date", "confidence")
            }
        };

        return new JsonObject
        {
            ["model"] = o.Model,
            ["max_tokens"] = o.MaxTokens,
            ["tools"] = new JsonArray(tool),
            ["tool_choice"] = new JsonObject { ["type"] = "tool", ["name"] = ToolName },
            ["messages"] = new JsonArray(new JsonObject
            {
                ["role"] = "user",
                ["content"] = new JsonArray(
                    new JsonObject
                    {
                        ["type"] = "image",
                        ["source"] = new JsonObject
                        {
                            ["type"] = "base64",
                            ["media_type"] = request.ContentType,
                            ["data"] = base64Image
                        }
                    },
                    new JsonObject { ["type"] = "text", ["text"] = prompt })
            })
        };
    }

    private static DateOnly? TryDate(JsonNode? node) =>
        node is JsonValue v && v.TryGetValue<string>(out var s) && DateOnly.TryParseExact(s, "yyyy-MM-dd", out var d) ? d : null;

    private static string Truncate(string s, int max) => s.Length <= max ? s : s[..max] + "…";
}

using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using Grn.Gateway.Data;
using Microsoft.Extensions.Options;

namespace Grn.Gateway.Extraction;

/// <summary>
/// Reads the photo with the local PaddleOCR service (ocr-service/), so photos stay on your network.
/// The OCR text is parsed with <see cref="ExpiryParser"/> and the supplier's template, and checked against the
/// phone's own reading. When the service is not running, the phone's text is parsed instead.
/// </summary>
public sealed class PaddleOcrReader(HttpClient http, ILogger<PaddleOcrReader> log) : IExpiryReader
{
    private static readonly DeviceTextReader Fallback = new();

    public string Name => "PaddleOcr";

    public sealed record OcrLine(string Text, double Confidence);

    public sealed record OcrResponse(string Text, List<OcrLine> Lines, int? Angle, string? Model, int ElapsedMs);

    public async Task<ReadResult> ReadAsync(ReadRequest request, CancellationToken ct)
    {
        OcrResponse? ocr;
        try
        {
            using var form = new MultipartFormDataContent();
            var image = new ByteArrayContent(await File.ReadAllBytesAsync(request.ImagePath, ct));
            image.Headers.ContentType = new MediaTypeHeaderValue(request.ContentType);
            form.Add(image, "image", Path.GetFileName(request.ImagePath));

            using var response = await http.PostAsync("ocr", form, ct);
            var code = (int)response.StatusCode;
            if (!response.IsSuccessStatusCode)
            {
                var body = await response.Content.ReadAsStringAsync(ct);
                if (code is 413 or 422 or 400)
                    return new ReadResult(ReaderStatus.Failed, Name, null, null, $"OCR service returned {code}: {Truncate(body)}");
                return FallBack(request, $"OCR service returned {code}");
            }
            ocr = await response.Content.ReadFromJsonAsync<OcrResponse>(JsonSerializerOptions.Web, ct);
        }
        catch (HttpRequestException ex)
        {
            return FallBack(request, $"OCR service unreachable: {ex.Message}");
        }
        catch (TaskCanceledException) when (!ct.IsCancellationRequested)
        {
            return FallBack(request, "OCR service timed out");
        }

        if (ocr is null)
            return FallBack(request, "OCR service returned an empty answer");

        return Interpret(ocr, request, Name);
    }

    /// <summary>Parses the OCR text and adjusts confidence by the recognizer's score and the phone's reading.</summary>
    internal static ReadResult Interpret(OcrResponse ocr, ReadRequest request, string source)
    {
        var parsed = ExpiryParser.Parse(ocr.Text, request.Options);
        var notes = parsed.Notes.ToList();
        if (ocr.Angle is > 0) notes.Add($"Photo was rotated {ocr.Angle} degrees; OCR straightened it.");

        if (parsed.ExpiryDate is null)
            return new ReadResult(ReaderStatus.NotFound, source, parsed with { Notes = notes }, ocr.Text, null);

        var confidence = parsed.Confidence;

        // A smudged or faint line gets a low score from the recognizer: carry that into the date's confidence.
        var chosen = parsed.Candidates.FirstOrDefault(c => c.Date == parsed.ExpiryDate)
                     ?? parsed.Candidates.FirstOrDefault(c => c.Label == DateLabel.Manufacture);
        if (chosen is not null)
        {
            var lineScores = ocr.Lines
                .Where(l => ExpiryParser.Normalize(l.Text).Contains(chosen.Text, StringComparison.Ordinal))
                .Select(l => l.Confidence)
                .ToList();
            if (lineScores.Count > 0 && lineScores.Min() < 0.95)
            {
                confidence *= lineScores.Min();
                notes.Add($"OCR was {lineScores.Min():0.00} sure of the line with the date.");
            }
        }

        // Two independent readers (phone and server) agreeing is strong evidence; disagreeing means review.
        if (!string.IsNullOrWhiteSpace(request.DeviceText))
        {
            var device = ExpiryParser.Parse(request.DeviceText, request.Options);
            if (device.ExpiryDate is { } d && d != parsed.ExpiryDate)
            {
                confidence = Math.Min(confidence, 0.5);
                notes.Add($"The phone read {d:yyyy-MM-dd}.");
            }
            else if (device.ExpiryDate == parsed.ExpiryDate)
            {
                confidence = Math.Max(confidence, device.Confidence);
            }
        }

        var reading = parsed with { Confidence = Math.Round(Math.Clamp(confidence, 0.05, 1), 2), Notes = notes };
        return new ReadResult(ReaderStatus.Read, source, reading, ocr.Text, null);
    }

    private ReadResult FallBack(ReadRequest request, string reason)
    {
        log.LogWarning("{Reason}; parsing the phone's text instead", reason);
        var result = Fallback.ReadAsync(request, CancellationToken.None).Result;
        return result with
        {
            Source = "DeviceText (OCR service unavailable)",
            Error = result.Error is null ? reason : $"{reason}. {result.Error}"
        };
    }

    private static string Truncate(string s) => s.Length <= 300 ? s : s[..300] + "…";
}

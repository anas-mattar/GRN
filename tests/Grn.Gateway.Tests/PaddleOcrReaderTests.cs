using System.Net;
using System.Text;
using Grn.Gateway.Data;
using Grn.Gateway.Extraction;
using Microsoft.Extensions.Logging.Abstractions;

namespace Grn.Gateway.Tests;

public class PaddleOcrReaderTests : IDisposable
{
    private static readonly ParseOptions Options = new() { Order = DateOrder.DMY, OrderKnown = true, Today = new DateOnly(2026, 12, 3) };
    private readonly string _image = Path.GetTempFileName();

    public PaddleOcrReaderTests() => File.WriteAllBytes(_image, [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]);

    public void Dispose() => File.Delete(_image);

    private sealed class FakeHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        public string? ContentType;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            ContentType = request.Content?.Headers.ContentType?.MediaType;
            await (request.Content?.ReadAsByteArrayAsync(ct) ?? Task.FromResult(Array.Empty<byte>()));
            return respond(request);
        }
    }

    private static HttpResponseMessage Json(HttpStatusCode status, string body) =>
        new(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };

    private static string Ocr(params (string Text, double Confidence)[] lines) =>
        System.Text.Json.JsonSerializer.Serialize(new
        {
            text = string.Join("\n", lines.Select(l => l.Text)),
            lines = lines.Select(l => new { text = l.Text, confidence = l.Confidence }),
            angle = 0,
            model = "medium",
            elapsedMs = 1200
        });

    private (PaddleOcrReader Reader, FakeHandler Handler) Create(Func<HttpRequestMessage, HttpResponseMessage> respond)
    {
        var handler = new FakeHandler(respond);
        var http = new HttpClient(handler) { BaseAddress = new Uri("http://127.0.0.1:5100/") };
        return (new PaddleOcrReader(http, NullLogger<PaddleOcrReader>.Instance), handler);
    }

    private ReadRequest Request(string? deviceText = null) => new(_image, "image/jpeg", deviceText, Options);

    [Fact]
    public async Task Reads_the_date_from_the_ocr_text()
    {
        var (reader, handler) = Create(r =>
        {
            Assert.Equal("http://127.0.0.1:5100/ocr", r.RequestUri!.ToString());
            return Json(HttpStatusCode.OK, Ocr(("SUNFLOWER OIL 1L", 0.99), ("MFG 01/12/2026", 1.0), ("EXP 12/05/2027 LOT A2405", 0.99)));
        });

        var result = await reader.ReadAsync(Request(), CancellationToken.None);

        Assert.Equal("multipart/form-data", handler.ContentType);
        Assert.Equal(ReaderStatus.Read, result.Status);
        Assert.Equal("PaddleOcr", result.Source);
        Assert.Equal(new DateOnly(2027, 5, 12), result.Reading!.ExpiryDate);
        Assert.Equal(new DateOnly(2026, 12, 1), result.Reading.ManufactureDate);
        Assert.True(result.Reading.Confidence >= 0.9);
    }

    [Fact]
    public async Task A_faint_line_lowers_confidence()
    {
        var (reader, _) = Create(_ => Json(HttpStatusCode.OK, Ocr(("EXP 12/05/2027", 0.6))));

        var result = await reader.ReadAsync(Request(), CancellationToken.None);

        Assert.Equal(new DateOnly(2027, 5, 12), result.Reading!.ExpiryDate);
        Assert.True(result.Reading.Confidence < 0.7, $"confidence {result.Reading.Confidence}");
    }

    [Fact]
    public async Task Disagreeing_with_the_phone_sends_it_to_review()
    {
        var (reader, _) = Create(_ => Json(HttpStatusCode.OK, Ocr(("EXP 25.06.27", 1.0))));

        var result = await reader.ReadAsync(Request(deviceText: "EXP 26.06.27"), CancellationToken.None);

        Assert.Equal(new DateOnly(2027, 6, 25), result.Reading!.ExpiryDate);
        Assert.True(result.Reading.Confidence <= 0.5);
        Assert.Contains(result.Reading.Notes, n => n.Contains("2027-06-26"));
    }

    [Fact]
    public async Task No_date_in_the_text()
    {
        var (reader, _) = Create(_ => Json(HttpStatusCode.OK, Ocr(("KEEP DRY", 0.99))));

        var result = await reader.ReadAsync(Request(), CancellationToken.None);

        Assert.Equal(ReaderStatus.NotFound, result.Status);
    }

    [Fact]
    public async Task Service_down_falls_back_to_the_phone_text()
    {
        var (reader, _) = Create(_ => throw new HttpRequestException("Connection refused"));

        var result = await reader.ReadAsync(Request(deviceText: "EXP 12/05/2027"), CancellationToken.None);

        Assert.Equal(ReaderStatus.Read, result.Status);
        Assert.Equal(new DateOnly(2027, 5, 12), result.Reading!.ExpiryDate);
        Assert.Contains("unavailable", result.Source);
        Assert.Contains("unreachable", result.Error);
    }

    [Fact]
    public async Task Unreadable_image_is_a_permanent_failure()
    {
        var (reader, _) = Create(_ => Json(HttpStatusCode.UnprocessableEntity,
            """{"detail":{"code":"UNREADABLE_IMAGE","message":"Image read Error"}}"""));

        var result = await reader.ReadAsync(Request(deviceText: "EXP 12/05/2027"), CancellationToken.None);

        Assert.Equal(ReaderStatus.Failed, result.Status);
    }
}

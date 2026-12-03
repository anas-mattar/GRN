using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using Grn.Gateway.Data;
using Grn.Gateway.Extraction;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;

namespace Grn.Gateway.Tests;

public class AnthropicReaderTests : IDisposable
{
    private static readonly ParseOptions Options = new() { Order = DateOrder.DMY, OrderKnown = true, Today = new DateOnly(2026, 12, 3) };
    private readonly string _image = Path.GetTempFileName();

    public AnthropicReaderTests() => File.WriteAllBytes(_image, [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]);

    public void Dispose() => File.Delete(_image);

    private sealed class FakeHandler(HttpStatusCode status, string body) : HttpMessageHandler
    {
        public HttpRequestMessage? Request;
        public string? RequestBody;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Request = request;
            RequestBody = await request.Content!.ReadAsStringAsync(ct);
            return new HttpResponseMessage(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
        }
    }

    private static string ToolReply(string input) =>
        $$"""{"content":[{"type":"tool_use","id":"t1","name":"report_expiry","input":{{input}}}],"stop_reason":"tool_use"}""";

    private (AnthropicExpiryReader Reader, FakeHandler Handler) Create(HttpStatusCode status, string body, string? apiKey = "test-key")
    {
        var handler = new FakeHandler(status, body);
        var http = new HttpClient(handler) { BaseAddress = new Uri("https://api.anthropic.com/") };
        var reader = new AnthropicExpiryReader(http,
            Microsoft.Extensions.Options.Options.Create(new AnthropicOptions { ApiKey = apiKey, Model = "claude-test" }),
            NullLogger<AnthropicExpiryReader>.Instance);
        return (reader, handler);
    }

    [Fact]
    public async Task Sends_the_image_and_forces_the_tool()
    {
        var (reader, handler) = Create(HttpStatusCode.OK,
            ToolReply("""{"printed_text":"EXP 12/05/2027","expiry_date":"2027-05-12","manufacture_date":null,"confidence":0.9}"""));

        var result = await reader.ReadAsync(new ReadRequest(_image, "image/jpeg", null, Options), CancellationToken.None);

        Assert.Equal(ReaderStatus.Read, result.Status);
        Assert.Equal(new DateOnly(2027, 5, 12), result.Reading!.ExpiryDate);
        Assert.Equal(0.95, result.Reading.Confidence); // model and parser agree: the higher confidence is kept

        Assert.Equal("https://api.anthropic.com/v1/messages", handler.Request!.RequestUri!.ToString());
        Assert.Equal("test-key", handler.Request.Headers.GetValues("x-api-key").Single());
        Assert.Equal("2023-06-01", handler.Request.Headers.GetValues("anthropic-version").Single());

        var body = JsonNode.Parse(handler.RequestBody!)!;
        Assert.Equal("claude-test", body["model"]!.GetValue<string>());
        Assert.Equal("report_expiry", body["tool_choice"]!["name"]!.GetValue<string>());
        var image = body["messages"]![0]!["content"]![0]!;
        Assert.Equal("image/jpeg", image["source"]!["media_type"]!.GetValue<string>());
        Assert.Equal(Convert.ToBase64String(File.ReadAllBytes(_image)), image["source"]!["data"]!.GetValue<string>());
    }

    [Fact]
    public async Task Disagreement_with_the_parser_lowers_confidence()
    {
        var (reader, _) = Create(HttpStatusCode.OK,
            ToolReply("""{"printed_text":"EXP 12/05/2027","expiry_date":"2027-12-05","manufacture_date":null,"confidence":0.9}"""));

        var result = await reader.ReadAsync(new ReadRequest(_image, "image/jpeg", null, Options), CancellationToken.None);

        Assert.Equal(new DateOnly(2027, 12, 5), result.Reading!.ExpiryDate);
        Assert.True(result.Reading.Confidence <= 0.5);
    }

    [Fact]
    public async Task No_date_found()
    {
        var (reader, _) = Create(HttpStatusCode.OK,
            ToolReply("""{"printed_text":"","expiry_date":null,"manufacture_date":null,"confidence":0.2}"""));

        var result = await reader.ReadAsync(new ReadRequest(_image, "image/jpeg", null, Options), CancellationToken.None);

        Assert.Equal(ReaderStatus.NotFound, result.Status);
    }

    [Theory]
    [InlineData(HttpStatusCode.TooManyRequests, ReaderStatus.Unavailable)]
    [InlineData(HttpStatusCode.InternalServerError, ReaderStatus.Unavailable)]
    [InlineData(HttpStatusCode.BadRequest, ReaderStatus.Failed)]
    public async Task Http_errors(HttpStatusCode status, ReaderStatus expected)
    {
        var (reader, _) = Create(status, """{"type":"error","error":{"type":"x","message":"boom"}}""");

        var result = await reader.ReadAsync(new ReadRequest(_image, "image/jpeg", null, Options), CancellationToken.None);

        Assert.Equal(expected, result.Status);
    }

    [Fact]
    public async Task Missing_api_key_is_unavailable_without_calling_the_api()
    {
        var (reader, handler) = Create(HttpStatusCode.OK, "{}", apiKey: null);

        var result = await reader.ReadAsync(new ReadRequest(_image, "image/jpeg", null, Options), CancellationToken.None);

        Assert.Equal(ReaderStatus.Unavailable, result.Status);
        Assert.Null(handler.Request);
    }
}

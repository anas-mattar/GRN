using System.Net;
using System.Net.Http.Json;
using Grn.Gateway.Security;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;

namespace Grn.Gateway.Tests;

public class ApiKeyValidatorTests
{
    private const string DeviceKey = "device-key-0123456789abcdef";
    private const string SupervisorKey = "supervisor-key-0123456789abcdef";

    [Fact]
    public void Classifies_keys()
    {
        var keys = new ApiKeyValidator([DeviceKey], [SupervisorKey]);

        Assert.True(keys.Enabled);
        Assert.Equal(CallerRole.Device, keys.Classify(DeviceKey));
        Assert.Equal(CallerRole.Supervisor, keys.Classify(SupervisorKey));
        Assert.Equal(CallerRole.None, keys.Classify("device-key-0123456789abcdeX"));
        Assert.Equal(CallerRole.None, keys.Classify(null));
        Assert.Equal(CallerRole.None, keys.Classify(""));
    }

    [Fact]
    public void No_keys_means_disabled()
    {
        Assert.False(new ApiKeyValidator([], ["  "]).Enabled);
    }

    [Fact]
    public void Short_keys_are_refused_at_startup()
    {
        Assert.Throws<InvalidOperationException>(() => new ApiKeyValidator(["short"], []));
    }
}

/// <summary>The real gateway in memory, with keys set, checked over HTTP.</summary>
public class ApiKeyHttpTests : IClassFixture<ApiKeyHttpTests.Factory>
{
    public const string DeviceKey = "device-key-0123456789abcdef";
    public const string SupervisorKey = "supervisor-key-0123456789abcdef";

    public sealed class Factory : WebApplicationFactory<Program>
    {
        private readonly string _dir = Directory.CreateTempSubdirectory("grn-gw-").FullName;

        protected override void ConfigureWebHost(IWebHostBuilder builder)
        {
            builder.UseSetting("Security:DeviceKeys:0", DeviceKey);
            builder.UseSetting("Security:SupervisorKeys:0", SupervisorKey);
            builder.UseSetting("Security:ExposeOpenApi", "false");
            builder.UseSetting("Storage:DatabasePath", Path.Combine(_dir, "test.db"));
            builder.UseSetting("Storage:ImagesPath", Path.Combine(_dir, "images"));
            builder.UseSetting("Extraction:Provider", "DeviceText");
            builder.UseSetting("Inventory:BaseUrl", "http://127.0.0.1:1"); // nothing there: no inventory needed here
            builder.UseSetting("Worker:IntervalSeconds", "3600");
        }

        protected override void Dispose(bool disposing)
        {
            base.Dispose(disposing);
            try { Directory.Delete(_dir, true); } catch (IOException) { }
        }
    }

    private readonly Factory _factory;

    public ApiKeyHttpTests(Factory factory) => _factory = factory;

    private HttpClient Client(string? key)
    {
        var client = _factory.CreateClient();
        if (key is not null) client.DefaultRequestHeaders.Add(ApiKeyValidator.Header, key);
        return client;
    }

    private static object StatusBody => new { operationIds = new[] { Guid.NewGuid() } };

    [Fact]
    public async Task No_key_is_refused()
    {
        var response = await Client(null).PostAsJsonAsync("/api/v1/receipts/status", StatusBody);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
        Assert.Contains("UNAUTHORIZED", await response.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task Wrong_key_is_refused()
    {
        var response = await Client("not-the-key-0123456789abcdef").PostAsJsonAsync("/api/v1/receipts/status", StatusBody);

        Assert.Equal(HttpStatusCode.Unauthorized, response.StatusCode);
    }

    [Fact]
    public async Task Device_key_can_use_the_app_endpoints()
    {
        var response = await Client(DeviceKey).PostAsJsonAsync("/api/v1/receipts/status", StatusBody);

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Theory]
    [InlineData("GET", "/api/v1/receipts?status=PendingReview")]
    [InlineData("GET", "/api/v1/scans/6f1c1c47-1111-4c9e-9a0e-000000000001/image")]
    [InlineData("POST", "/api/v1/receipts/6f1c1c47-1111-4c9e-9a0e-000000000001/approve")]
    [InlineData("POST", "/api/v1/receipts/6f1c1c47-1111-4c9e-9a0e-000000000001/reject")]
    public async Task Device_key_cannot_review(string method, string path)
    {
        var request = new HttpRequestMessage(new HttpMethod(method), path) { Content = JsonContent.Create(new { }) };

        var response = await Client(DeviceKey).SendAsync(request);

        Assert.Equal(HttpStatusCode.Forbidden, response.StatusCode);
    }

    [Fact]
    public async Task Supervisor_key_can_review()
    {
        var response = await Client(SupervisorKey).GetAsync("/api/v1/receipts?status=PendingReview");

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
    }

    [Fact]
    public async Task OpenApi_can_be_hidden()
    {
        var response = await Client(SupervisorKey).GetAsync("/openapi/v1.json");

        Assert.Equal(HttpStatusCode.NotFound, response.StatusCode);
    }

    [Fact]
    public async Task Same_photo_uploaded_twice_at_once_is_stored_and_read_once()
    {
        var scanId = Guid.NewGuid().ToString();
        var jpeg = new byte[] { 0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, (byte)'J', (byte)'F', (byte)'I', (byte)'F', 0, 1 };

        HttpRequestMessage Upload()
        {
            var form = new MultipartFormDataContent
            {
                { new StringContent(scanId), "scanId" },
                { new StringContent("EXP 12/05/2027"), "deviceText" }
            };
            var image = new ByteArrayContent(jpeg);
            image.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("image/jpeg");
            form.Add(image, "image", "carton.jpg");
            return new HttpRequestMessage(HttpMethod.Post, "/api/v1/scans") { Content = form };
        }

        var client = Client(DeviceKey);
        var responses = await Task.WhenAll(Enumerable.Range(0, 4).Select(_ => client.SendAsync(Upload())));

        Assert.All(responses, r => Assert.True(r.IsSuccessStatusCode, $"HTTP {(int)r.StatusCode}"));
        Assert.Single(responses, r => r.StatusCode == HttpStatusCode.Created);
        Assert.True(responses.Single(r => r.StatusCode == HttpStatusCode.Created).Headers.Contains("Server-Timing"));
        foreach (var r in responses)
            Assert.Contains("\"expiryDate\":\"2027-05-12\"", await r.Content.ReadAsStringAsync());
    }
}

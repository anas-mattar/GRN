using Grn.Gateway.Extraction;

namespace Grn.Gateway;

/// <summary>The internal inventory system's API (the mock server during development).</summary>
public sealed class InventoryOptions
{
    public string BaseUrl { get; set; } = "http://localhost:5080";
    public int TimeoutSeconds { get; set; } = 15;
}

public sealed class StorageOptions
{
    /// <summary>SQLite file. Relative paths are resolved from the application folder.</summary>
    public string DatabasePath { get; set; } = "data/gateway.db";

    /// <summary>Folder where carton photos are kept as audit evidence.</summary>
    public string ImagesPath { get; set; } = "data/images";

    public long MaxImageBytes { get; set; } = 8 * 1024 * 1024;
}

public sealed class ExtractionOptions
{
    /// <summary>
    /// Which reader the server uses on each photo:
    /// PaddleOcr = local OCR service in ocr-service/ (photos stay on your network);
    /// Anthropic = Claude vision model (needs Anthropic:ApiKey; photos are sent to Anthropic);
    /// DeviceText = parse the OCR text sent by the phone (no image reading on the server);
    /// Auto = Anthropic when an API key is set, else PaddleOcr when PaddleOcr:BaseUrl is set, else DeviceText.
    /// </summary>
    public string Provider { get; set; } = "Auto";

    /// <summary>Date order assumed for suppliers that have no template below.</summary>
    public DateOrder DefaultDateOrder { get; set; } = DateOrder.DMY;

    /// <summary>A server reading below this confidence goes to review instead of being posted.</summary>
    public double MinConfidence { get; set; } = 0.7;

    /// <summary>Attempts to read a photo while the reader is unavailable before deciding without it.</summary>
    public int MaxAttempts { get; set; } = 5;

    /// <summary>Date format per supplier id. Suppliers not listed use <see cref="DefaultDateOrder"/> and are treated as unknown.</summary>
    public Dictionary<string, SupplierFormat> Suppliers { get; set; } = new();
}

public sealed class SupplierFormat
{
    public DateOrder DateOrder { get; set; } = DateOrder.DMY;
}

/// <summary>The local OCR service (ocr-service/app.py).</summary>
public sealed class PaddleOcrOptions
{
    /// <summary>Empty disables it under Provider=Auto.</summary>
    public string? BaseUrl { get; set; } = "http://127.0.0.1:5100";

    /// <summary>The medium model takes a few seconds per photo on a CPU; allow for a busy moment.</summary>
    public int TimeoutSeconds { get; set; } = 30;
}

public sealed class AnthropicOptions
{
    /// <summary>Never commit this: set it with the environment variable Anthropic__ApiKey or dotnet user-secrets.</summary>
    public string? ApiKey { get; set; }
    public string BaseUrl { get; set; } = "https://api.anthropic.com";
    public string Model { get; set; } = "claude-sonnet-5-5";
    public int MaxTokens { get; set; } = 1024;
    public int TimeoutSeconds { get; set; } = 45;
}

public sealed class ValidationOptions
{
    /// <summary>An expiry later than today + shelf life + this margin is suspicious (probably misread).</summary>
    public double ShelfLifeTolerancePercent { get; set; } = 10;

    /// <summary>Minimum remaining shelf life to accept a carton, as a percentage of the full shelf life. 0 disables the rule.</summary>
    public double MinRemainingShelfLifePercent { get; set; }

    /// <summary>Send a carton to review when its date differs from cartons already received on the same PO line and lot.</summary>
    public bool ReviewOnBatchMismatch { get; set; } = true;
}

/// <summary>Who may call the gateway, and how often.</summary>
public sealed class SecurityOptions
{
    /// <summary>
    /// Web pages (origins) allowed to call the gateway from a browser, e.g. a future supervisor web page.
    /// Empty: no browser page from another origin may call it. Phone apps are not affected by CORS.
    /// </summary>
    public string[] CorsAllowedOrigins { get; set; } = [];

    /// <summary>Requests per minute from one device (IP address) to any endpoint.</summary>
    public int RequestsPerMinute { get; set; } = 300;

    /// <summary>Photo uploads per minute from one device: one carton every 2 seconds is 30.</summary>
    public int ScansPerMinute { get; set; } = 60;

    /// <summary>
    /// Keys for the phones (X-Api-Key header). When neither list has a key, the API is open: development only.
    /// Generate keys with deploy\new-key.ps1; never commit them.
    /// </summary>
    public string[] DeviceKeys { get; set; } = [];

    /// <summary>Keys that also allow approving, rejecting and browsing receipts and photos.</summary>
    public string[] SupervisorKeys { get; set; } = [];

    /// <summary>
    /// Header holding the caller's real IP address when behind a proxy, e.g. CF-Connecting-IP behind
    /// Cloudflare Tunnel. Leave empty when phones connect directly, or the header could be forged.
    /// </summary>
    public string? ClientIpHeader { get; set; }

    /// <summary>Serve the API description at /openapi/v1.json.</summary>
    public bool ExposeOpenApi { get; set; } = true;
}

public sealed class WorkerOptions
{
    public int IntervalSeconds { get; set; } = 10;
    public int MaxBackoffSeconds { get; set; } = 300;
}

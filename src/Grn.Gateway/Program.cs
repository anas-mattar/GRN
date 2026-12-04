using System.Text.Json.Serialization;
using Grn.Gateway;
using Grn.Gateway.Data;
using Grn.Gateway.Extraction;
using Grn.Gateway.Inventory;
using Grn.Gateway.Receipts;
using Grn.Gateway.Security;
using Grn.Gateway.Sync;
using System.Threading.RateLimiting;
using Microsoft.AspNetCore.RateLimiting;
using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

var builder = WebApplication.CreateBuilder(args);
var config = builder.Configuration;

builder.Services.Configure<InventoryOptions>(config.GetSection("Inventory"));
builder.Services.Configure<StorageOptions>(config.GetSection("Storage"));
builder.Services.Configure<ExtractionOptions>(config.GetSection("Extraction"));
builder.Services.Configure<AnthropicOptions>(config.GetSection("Anthropic"));
builder.Services.Configure<PaddleOcrOptions>(config.GetSection("PaddleOcr"));
builder.Services.Configure<ValidationOptions>(config.GetSection("Validation"));
builder.Services.Configure<WorkerOptions>(config.GetSection("Worker"));
builder.Services.Configure<SyncOptions>(config.GetSection("Sync"));
var security = config.GetSection("Security").Get<SecurityOptions>() ?? new SecurityOptions();

var storage = config.GetSection("Storage").Get<StorageOptions>() ?? new StorageOptions();
var dbPath = Path.Combine(builder.Environment.ContentRootPath, storage.DatabasePath);
Directory.CreateDirectory(Path.GetDirectoryName(dbPath)!);
builder.Services.AddDbContext<GatewayDb>(o => o.UseSqlite($"Data Source={dbPath}"));

builder.Services.AddSingleton(TimeProvider.System);
builder.Services.AddMemoryCache();

var inventoryOptions = config.GetSection("Inventory").Get<InventoryOptions>() ?? new InventoryOptions();
builder.Services.AddHttpClient<InventoryClient>(c =>
{
    c.BaseAddress = new Uri(inventoryOptions.BaseUrl.TrimEnd('/') + "/");
    c.Timeout = TimeSpan.FromSeconds(inventoryOptions.TimeoutSeconds);
});

// Server-side reader. Auto: Claude when an API key is set, else the local OCR service when configured,
// else the phone's OCR text.
var anthropic = config.GetSection("Anthropic").Get<AnthropicOptions>() ?? new AnthropicOptions();
var paddle = config.GetSection("PaddleOcr").Get<PaddleOcrOptions>() ?? new PaddleOcrOptions();
var provider = (config["Extraction:Provider"] ?? "Auto").Trim();
var reader = provider.ToLowerInvariant() switch
{
    "anthropic" => "Anthropic",
    "paddleocr" => "PaddleOcr",
    "devicetext" => "DeviceText",
    "auto" when !string.IsNullOrWhiteSpace(anthropic.ApiKey) => "Anthropic",
    "auto" when !string.IsNullOrWhiteSpace(paddle.BaseUrl) => "PaddleOcr",
    "auto" => "DeviceText",
    _ => throw new InvalidOperationException(
        $"Extraction:Provider '{provider}' is not one of Auto, PaddleOcr, Anthropic, DeviceText.")
};
switch (reader)
{
    case "Anthropic":
        builder.Services.AddHttpClient<IExpiryReader, AnthropicExpiryReader>(c =>
        {
            c.BaseAddress = new Uri(anthropic.BaseUrl.TrimEnd('/') + "/");
            c.Timeout = TimeSpan.FromSeconds(anthropic.TimeoutSeconds);
        });
        break;
    case "PaddleOcr":
        if (string.IsNullOrWhiteSpace(paddle.BaseUrl))
            throw new InvalidOperationException("Extraction:Provider is PaddleOcr but PaddleOcr:BaseUrl is empty.");
        builder.Services.AddHttpClient<IExpiryReader, PaddleOcrReader>(c =>
        {
            c.BaseAddress = new Uri(paddle.BaseUrl.TrimEnd('/') + "/");
            c.Timeout = TimeSpan.FromSeconds(paddle.TimeoutSeconds);
        });
        break;
    default:
        builder.Services.AddSingleton<IExpiryReader, DeviceTextReader>();
        break;
}

builder.Services.AddScoped<ScanService>();
builder.Services.AddScoped<ReceiptProcessor>();
builder.Services.AddSingleton<BootstrapService>();
builder.Services.AddHostedService<ReceiptWorker>();

builder.Services.AddOpenApi();
builder.Services.ConfigureHttpJsonOptions(o => o.SerializerOptions.Converters.Add(new JsonStringEnumConverter()));
builder.Services.Configure<RouteHandlerOptions>(o => o.ThrowOnBadRequest = true);
// Browsers only: listed origins may call the API. Phone apps do not use CORS.
builder.Services.AddCors(o => o.AddDefaultPolicy(p =>
{
    if (security.CorsAllowedOrigins.Length > 0)
        p.WithOrigins(security.CorsAllowedOrigins).AllowAnyHeader().AllowAnyMethod();
}));

// Per-device (IP address) limits so one device cannot flood the server or the OCR service.
builder.Services.AddRateLimiter(o =>
{
    // Behind Cloudflare Tunnel every request arrives from the tunnel container; the phone's real address is in
    // the header Cloudflare adds (Security:ClientIpHeader = CF-Connecting-IP).
    string Device(HttpContext c) =>
        (security.ClientIpHeader is { Length: > 0 } h ? c.Request.Headers[h].FirstOrDefault() : null)
        ?? c.Connection.RemoteIpAddress?.ToString() ?? "unknown";

    o.GlobalLimiter = PartitionedRateLimiter.Create<HttpContext, string>(c =>
        RateLimitPartition.GetFixedWindowLimiter(Device(c), _ => new FixedWindowRateLimiterOptions
        {
            PermitLimit = Math.Max(1, security.RequestsPerMinute),
            Window = TimeSpan.FromMinutes(1)
        }));
    o.AddPolicy("scans", c =>
        RateLimitPartition.GetFixedWindowLimiter(Device(c), _ => new FixedWindowRateLimiterOptions
        {
            PermitLimit = Math.Max(1, security.ScansPerMinute),
            Window = TimeSpan.FromMinutes(1)
        }));
    o.OnRejected = async (context, ct) =>
    {
        context.HttpContext.Response.StatusCode = StatusCodes.Status429TooManyRequests;
        if (context.Lease.TryGetMetadata(MetadataName.RetryAfter, out var retry))
            context.HttpContext.Response.Headers.RetryAfter = ((int)retry.TotalSeconds).ToString();
        await context.HttpContext.Response.WriteAsJsonAsync(
            new ApiError("TOO_MANY_REQUESTS", "Too many requests from this device; try again shortly."), ct);
    };
});

var apiKeys = new ApiKeyValidator(security.DeviceKeys, security.SupervisorKeys);

var app = builder.Build();
if (!apiKeys.Enabled)
    app.Logger.LogWarning("No access keys are set (Security:DeviceKeys, Security:SupervisorKeys): anyone who can " +
                          "reach this server can use it. Set them before exposing it outside a test network.");

using (var scope = app.Services.CreateScope())
{
    // Creates the SQLite schema on first run. Switch to EF migrations before the schema needs to evolve in production.
    var db = scope.ServiceProvider.GetRequiredService<GatewayDb>();
    db.Database.EnsureCreated();
    // WAL lets the background worker write while requests read, instead of blocking each other.
    // The setting is stored in the database file.
    db.Database.ExecuteSqlRaw("PRAGMA journal_mode=WAL;");
}
app.Logger.LogInformation("Server-side expiry reader: {Reader}; inventory API: {Inventory}", reader switch
{
    "Anthropic" => $"Anthropic ({anthropic.Model}): photos are sent to Anthropic",
    "PaddleOcr" => $"PaddleOcr at {paddle.BaseUrl}: photos stay on this network",
    _ => "DeviceText (no image reading on the server)"
}, inventoryOptions.BaseUrl);

app.UseCors();
app.UseRouting();
app.UseRateLimiter(); // before the key check, so wrong keys are throttled too
app.UseApiKeys(apiKeys);

// Malformed JSON, missing form fields or wrong types -> the same error body as every other failure.
app.Use(async (ctx, next) =>
{
    try
    {
        await next();
    }
    catch (BadHttpRequestException ex) when (!ctx.Response.HasStarted)
    {
        ctx.Response.StatusCode = ex.StatusCode;
        await ctx.Response.WriteAsJsonAsync(new ApiError("VALIDATION_ERROR", ex.Message));
    }
    catch (InventoryUnavailableException ex) when (!ctx.Response.HasStarted)
    {
        ctx.Response.StatusCode = StatusCodes.Status503ServiceUnavailable;
        await ctx.Response.WriteAsJsonAsync(new ApiError("INVENTORY_UNAVAILABLE", ex.Message));
    }
});

if (security.ExposeOpenApi) app.MapOpenApi(); // contract at /openapi/v1.json

app.MapGet("/", () => Results.Ok(new
{
    service = "GRN Gateway",
    contract = "/openapi/v1.json",
    reader
})).ExcludeFromDescription();

var api = app.MapGroup("/api/v1");

// ---------------- Offline data for the app ----------------

api.MapGet("/sync/bootstrap", (BootstrapService bootstrap, CancellationToken ct) => bootstrap.GetAsync(ct))
    .WithName("GetBootstrap").WithTags("Sync")
    .WithSummary("Open purchase orders, items and supplier date formats for the app to cache for offline work.")
    .Produces<BootstrapResponse>()
    .Produces<ApiError>(503);

api.MapGet("/purchase-orders/{purchaseOrderId}", async (string purchaseOrderId, InventoryClient inventory, CancellationToken ct) =>
        await inventory.GetPurchaseOrderAsync(purchaseOrderId, ct) is { } po
            ? Results.Ok(po)
            : Error(404, "PO_NOT_FOUND", $"Purchase order '{purchaseOrderId}' was not found."))
    .WithName("GetPurchaseOrder").WithTags("Sync")
    .WithSummary("Refresh one purchase order (remaining cartons per line).")
    .Produces<InvPurchaseOrder>()
    .Produces<ApiError>(404)
    .Produces<ApiError>(503);

// ---------------- Photos ----------------

api.MapPost("/scans", async (
        [FromForm] string? scanId, [FromForm] string? supplierId, [FromForm] string? itemId, [FromForm] string? deviceText,
        IFormFile? image, GatewayDb db, ScanService scans, IOptions<StorageOptions> st, IOptions<ExtractionOptions> ex,
        HttpContext http, CancellationToken ct) =>
    {
        if (!Guid.TryParse(scanId, out var id) || id == Guid.Empty)
            return Error(400, "VALIDATION_ERROR", "scanId is required and must be a non-empty GUID generated by the app.");

        var gate = ScanService.LockFor(id);
        await gate.WaitAsync(ct);
        try
        {
        // Idempotent: a re-sent photo returns the first result and is not read again.
        if (await db.Scans.FindAsync([id], ct) is { } existing)
            return Results.Ok(ScanResponse.From(existing, ex.Value.MinConfidence));

        if (image is null || image.Length == 0)
            return Error(400, "VALIDATION_ERROR", "image is required.");
        if (image.Length > st.Value.MaxImageBytes)
            return Error(413, "IMAGE_TOO_LARGE", $"The photo is {image.Length / 1024} KB; the limit is {st.Value.MaxImageBytes / 1024} KB.");

        byte[] bytes;
        await using (var stream = image.OpenReadStream())
        using (var buffer = new MemoryStream((int)image.Length))
        {
            await stream.CopyToAsync(buffer, ct);
            bytes = buffer.ToArray();
        }

        var contentType = ScanService.DetectImageType(bytes);
        if (contentType is null)
            return Error(415, "UNSUPPORTED_IMAGE", "Only JPEG, PNG and WebP photos are accepted.");

        var clock = System.Diagnostics.Stopwatch.StartNew();
        var scan = await scans.SaveAsync(id, bytes, contentType, supplierId, itemId, deviceText, ct);
        await scans.ExtractAsync(scan, ct);
        // Visible in browser dev tools and to the app: time spent on the server for this photo.
        http.Response.Headers["Server-Timing"] = $"read;dur={clock.ElapsedMilliseconds}";
        return Results.Created($"/api/v1/scans/{id}", ScanResponse.From(scan, ex.Value.MinConfidence));
        }
        finally
        {
            gate.Release();
        }
    })
    .DisableAntiforgery()
    .RequireRateLimiting("scans")
    .Accepts<IFormFile>("multipart/form-data")
    .WithName("UploadScan").WithTags("Scans")
    .WithSummary("Upload a carton photo and get the expiry date the server read from it.")
    .WithDescription(
        "multipart/form-data fields: scanId (GUID generated by the app, required), image (JPEG/PNG/WebP, required; " +
        "resize to about 1600 px on the long edge), supplierId and itemId (optional: choose the supplier's date format " +
        "and the item's shelf life), deviceText (optional: the OCR text read on the phone). " +
        "Re-sending the same scanId returns 200 with the first result.")
    .Produces<ScanResponse>(201)
    .Produces<ScanResponse>(200)
    .Produces<ApiError>(400)
    .Produces<ApiError>(413)
    .Produces<ApiError>(415)
    .Produces<ApiError>(429);

api.MapGet("/scans/{scanId:guid}", async (Guid scanId, GatewayDb db, IOptions<ExtractionOptions> ex, CancellationToken ct) =>
        await db.Scans.FindAsync([scanId], ct) is { } scan
            ? Results.Ok(ScanResponse.From(scan, ex.Value.MinConfidence))
            : Error(404, "SCAN_NOT_FOUND", $"Scan {scanId} was not found."))
    .WithName("GetScan").WithTags("Scans")
    .Produces<ScanResponse>()
    .Produces<ApiError>(404);

api.MapGet("/scans/{scanId:guid}/image", async (Guid scanId, GatewayDb db, ScanService scans, CancellationToken ct) =>
    {
        var scan = await db.Scans.FindAsync([scanId], ct);
        if (scan is null) return Error(404, "SCAN_NOT_FOUND", $"Scan {scanId} was not found.");
        var path = scans.FullImagePath(scan);
        return File.Exists(path)
            ? Results.File(path, scan.ContentType)
            : Error(404, "IMAGE_MISSING", "The photo file is no longer on disk.");
    })
    .WithName("GetScanImage").WithTags("Scans")
    .RequireSupervisor()
    .WithSummary("The stored photo, for supervisors reviewing a receipt.")
    .Produces(200, contentType: "image/jpeg")
    .Produces<ApiError>(404);

// ---------------- Receipts ----------------

api.MapPost("/receipts", async (CreateReceiptRequest r, GatewayDb db, ReceiptProcessor processor, TimeProvider clock,
        HttpContext http, CancellationToken ct) =>
    {
        if (r.OperationId == Guid.Empty)
            return Error(400, "VALIDATION_ERROR", "operationId is required and must be a non-empty GUID generated by the app.");
        if (string.IsNullOrWhiteSpace(r.PurchaseOrderId) || r.LineId <= 0)
            return Error(400, "VALIDATION_ERROR", "purchaseOrderId and lineId are required.");
        if (r.Cartons <= 0)
            return Error(400, "VALIDATION_ERROR", "cartons must be greater than zero.");
        if (r.ConfirmedSource is not (null or "Device" or "Server"))
            return Error(400, "VALIDATION_ERROR", "confirmedSource must be Device or Server.");

        if (await db.Receipts.FindAsync([r.OperationId], ct) is { } existing)
        {
            var same = existing.ScanId == r.ScanId && existing.PurchaseOrderId == r.PurchaseOrderId
                       && existing.LineId == r.LineId && existing.ConfirmedExpiryDate == r.ConfirmedExpiryDate
                       && (existing.Cartons == r.Cartons || existing.ReviewedAt is not null);
            if (!same)
                return Error(409, "OPERATION_ID_CONFLICT", "This operationId was already used with different data.");
            http.Response.Headers["Idempotent-Replay"] = "true";
            return Results.Ok(ReceiptResponse.From(existing, await db.Scans.FindAsync([existing.ScanId], ct)));
        }

        if (await db.Scans.FindAsync([r.ScanId], ct) is null)
            return Error(404, "SCAN_NOT_FOUND", $"Scan {r.ScanId} was not found; upload the photo first.");

        var now = clock.GetUtcNow().UtcDateTime;
        db.Receipts.Add(new Receipt
        {
            OperationId = r.OperationId,
            ScanId = r.ScanId,
            PurchaseOrderId = r.PurchaseOrderId.Trim(),
            LineId = r.LineId,
            Cartons = r.Cartons,
            ConfirmedExpiryDate = r.ConfirmedExpiryDate,
            ConfirmedSource = r.ConfirmedSource,
            LotNumber = string.IsNullOrWhiteSpace(r.LotNumber) ? null : r.LotNumber.Trim(),
            CapturedAt = r.CapturedAt,
            ReceivedBy = r.ReceivedBy,
            CreatedAt = now,
            UpdatedAt = now
        });
        await db.SaveChangesAsync(ct);

        await processor.ProcessAsync(r.OperationId, ct);

        var receipt = (await db.Receipts.FindAsync([r.OperationId], ct))!;
        return Results.Created($"/api/v1/receipts/{r.OperationId}",
            ReceiptResponse.From(receipt, await db.Scans.FindAsync([receipt.ScanId], ct)));
    })
    .WithName("CreateReceipt").WithTags("Receipts")
    .WithSummary("Submit received cartons. The server validates the date, then posts to inventory or sends it to review.")
    .WithDescription(
        "Idempotent on operationId: re-sending returns 200 with the current state and the header Idempotent-Replay: true. " +
        "The returned status is Posted, PendingReview (see issues), Queued or Received (waiting for a retry; see nextAttemptAt).")
    .Produces<ReceiptResponse>(201)
    .Produces<ReceiptResponse>(200)
    .Produces<ApiError>(400)
    .Produces<ApiError>(404)
    .Produces<ApiError>(409);

api.MapGet("/receipts/{operationId:guid}", async (Guid operationId, GatewayDb db, CancellationToken ct) =>
        await db.Receipts.FindAsync([operationId], ct) is { } r
            ? Results.Ok(ReceiptResponse.From(r, await db.Scans.FindAsync([r.ScanId], ct)))
            : Error(404, "RECEIPT_NOT_FOUND", $"Receipt {operationId} was not found."))
    .WithName("GetReceipt").WithTags("Receipts")
    .Produces<ReceiptResponse>()
    .Produces<ApiError>(404);

api.MapPost("/receipts/status", async (ReceiptStatusRequest body, GatewayDb db, CancellationToken ct) =>
    {
        var ids = (body.OperationIds ?? []).Distinct().ToList();
        if (ids.Count > 200)
            return Error(400, "VALIDATION_ERROR", "Ask for at most 200 receipts at a time.");

        var receipts = await db.Receipts.AsNoTracking().Where(r => ids.Contains(r.OperationId)).ToListAsync(ct);
        var scanIds = receipts.Select(r => r.ScanId).ToList();
        var scans = await db.Scans.AsNoTracking().Where(s => scanIds.Contains(s.ScanId)).ToDictionaryAsync(s => s.ScanId, ct);
        return Results.Ok(receipts.Select(r => ReceiptResponse.From(r, scans.GetValueOrDefault(r.ScanId))).ToList());
    })
    .WithName("GetReceiptStatuses").WithTags("Receipts")
    .WithSummary("Current state of several receipts in one call (the app follows its open receipts with this).")
    .WithDescription("Unknown operation ids are left out of the answer. At most 200 ids per call.")
    .Produces<List<ReceiptResponse>>()
    .Produces<ApiError>(400);

api.MapGet("/receipts", async (ReceiptStatus? status, string? purchaseOrderId, int? take, GatewayDb db, CancellationToken ct) =>
    {
        var query = db.Receipts.AsNoTracking().AsQueryable();
        if (status is not null) query = query.Where(r => r.Status == status);
        if (!string.IsNullOrWhiteSpace(purchaseOrderId)) query = query.Where(r => r.PurchaseOrderId == purchaseOrderId);
        var receipts = await query.OrderByDescending(r => r.CreatedAt).Take(Math.Clamp(take ?? 100, 1, 500)).ToListAsync(ct);

        var scanIds = receipts.Select(r => r.ScanId).ToList();
        var scans = await db.Scans.AsNoTracking().Where(s => scanIds.Contains(s.ScanId)).ToDictionaryAsync(s => s.ScanId, ct);
        return Results.Ok(receipts.Select(r => ReceiptResponse.From(r, scans.GetValueOrDefault(r.ScanId))).ToList());
    })
    .WithName("ListReceipts").WithTags("Receipts")
    .RequireSupervisor()
    .WithSummary("List receipts, newest first. Use ?status=PendingReview for the supervisor's queue.")
    .Produces<List<ReceiptResponse>>();

api.MapPost("/receipts/{operationId:guid}/approve", async (Guid operationId, ApproveRequest body, GatewayDb db,
        ReceiptProcessor processor, CancellationToken ct) =>
    {
        var (ok, error) = await processor.ApproveAsync(operationId, body.ExpiryDate, body.Cartons, body.ReviewedBy, body.Note, ct);
        if (!ok) return ReviewError(error!);
        var r = (await db.Receipts.FindAsync([operationId], ct))!;
        return Results.Ok(ReceiptResponse.From(r, await db.Scans.FindAsync([r.ScanId], ct)));
    })
    .WithName("ApproveReceipt").WithTags("Review")
    .RequireSupervisor()
    .WithSummary("Approve a receipt in review, optionally correcting the expiry date or cartons, and post it.")
    .Produces<ReceiptResponse>()
    .Produces<ApiError>(400)
    .Produces<ApiError>(404)
    .Produces<ApiError>(409);

api.MapPost("/receipts/{operationId:guid}/reject", async (Guid operationId, RejectRequest body, GatewayDb db,
        ReceiptProcessor processor, CancellationToken ct) =>
    {
        var (ok, error) = await processor.RejectAsync(operationId, body.ReviewedBy, body.Reason, ct);
        if (!ok) return ReviewError(error!);
        var r = (await db.Receipts.FindAsync([operationId], ct))!;
        return Results.Ok(ReceiptResponse.From(r, await db.Scans.FindAsync([r.ScanId], ct)));
    })
    .WithName("RejectReceipt").WithTags("Review")
    .RequireSupervisor()
    .WithSummary("Reject a receipt in review; it is never posted to inventory.")
    .Produces<ReceiptResponse>()
    .Produces<ApiError>(404)
    .Produces<ApiError>(409);

app.Run();

static IResult Error(int status, string code, string message) =>
    Results.Json(new ApiError(code, message), statusCode: status);

static IResult ReviewError(string code) => code switch
{
    "RECEIPT_NOT_FOUND" => Error(404, code, "Receipt not found."),
    "NOT_PENDING_REVIEW" => Error(409, code, "Only receipts in PendingReview can be approved or rejected."),
    "EXPIRY_DATE_REQUIRED" => Error(400, code, "This receipt has no expiry date; send expiryDate in the approval."),
    "INVALID_CARTONS" => Error(400, code, "cartons must be greater than zero."),
    _ => Error(400, code, code)
};

/// <summary>Visible to the integration tests (WebApplicationFactory).</summary>
public partial class Program;

using System.Text.Json;
using Grn.Gateway.Data;
using Grn.Gateway.Inventory;
using Microsoft.Extensions.Options;

namespace Grn.Gateway.Extraction;

public sealed class ScanService(
    GatewayDb db,
    IExpiryReader reader,
    InventoryClient inventory,
    IOptions<ExtractionOptions> extraction,
    IOptions<StorageOptions> storage,
    IHostEnvironment env,
    TimeProvider clock,
    ILogger<ScanService> log)
{
    // Striped locks: two uploads of the same photo at the same moment (the app's background check and its
    // sync) are handled one after the other, so the second gets the first one's result.
    private static readonly SemaphoreSlim[] Locks = Enumerable.Range(0, 64).Select(_ => new SemaphoreSlim(1, 1)).ToArray();

    public static SemaphoreSlim LockFor(Guid scanId) => Locks[(scanId.GetHashCode() & int.MaxValue) % Locks.Length];

    private static readonly Dictionary<string, string> Extensions = new()
    {
        ["image/jpeg"] = ".jpg",
        ["image/png"] = ".png",
        ["image/webp"] = ".webp",
    };

    /// <summary>Checks the file really is a JPEG, PNG or WebP by its first bytes and returns its content type.</summary>
    public static string? DetectImageType(ReadOnlySpan<byte> head)
    {
        if (head.Length >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF) return "image/jpeg";
        if (head.Length >= 8 && head[..8].SequenceEqual(new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A })) return "image/png";
        if (head.Length >= 12 && head[..4].SequenceEqual("RIFF"u8) && head[8..12].SequenceEqual("WEBP"u8)) return "image/webp";
        return null;
    }

    /// <summary>Stores the photo under data/images/yyyy/MM/dd/{scanId}.ext and creates the scan record.</summary>
    public async Task<Scan> SaveAsync(Guid scanId, byte[] bytes, string contentType, string? supplierId, string? itemId,
        string? deviceText, CancellationToken ct)
    {
        var now = clock.GetUtcNow().UtcDateTime;
        var root = Path.Combine(env.ContentRootPath, storage.Value.ImagesPath);
        var relative = Path.Combine(now.ToString("yyyy"), now.ToString("MM"), now.ToString("dd"), scanId.ToString("N") + Extensions[contentType]);
        var full = Path.Combine(root, relative);
        Directory.CreateDirectory(Path.GetDirectoryName(full)!);
        await File.WriteAllBytesAsync(full, bytes, ct);

        var scan = new Scan
        {
            ScanId = scanId,
            SupplierId = Clean(supplierId),
            ItemId = Clean(itemId),
            ImagePath = relative,
            ContentType = contentType,
            SizeBytes = bytes.Length,
            DeviceText = string.IsNullOrWhiteSpace(deviceText) ? null : deviceText.Trim(),
            CreatedAt = now
        };
        db.Scans.Add(scan);
        await db.SaveChangesAsync(ct);
        return scan;
    }

    public string FullImagePath(Scan scan) => Path.Combine(env.ContentRootPath, storage.Value.ImagesPath, scan.ImagePath);

    /// <summary>Supplier template from configuration; unknown suppliers get the default order flagged as a guess.</summary>
    public ParseOptions BuildParseOptions(string? supplierId, int? shelfLifeDays)
    {
        var o = extraction.Value;
        SupplierFormat? format = null;
        var known = supplierId is not null && o.Suppliers.TryGetValue(supplierId, out format);
        return new ParseOptions
        {
            Order = format?.DateOrder ?? o.DefaultDateOrder,
            OrderKnown = known,
            ShelfLifeDays = shelfLifeDays,
            Today = DateOnly.FromDateTime(clock.GetLocalNow().DateTime)
        };
    }

    /// <summary>Runs the configured reader on the photo and stores the result on the scan. Never throws for reader problems.</summary>
    public async Task ExtractAsync(Scan scan, CancellationToken ct)
    {
        int? shelfLife = null;
        if (scan.ItemId is not null)
        {
            try
            {
                shelfLife = (await inventory.GetItemAsync(scan.ItemId, ct))?.ShelfLifeDays;
            }
            catch (Exception ex) when (ex is InventoryUnavailableException or InventoryRequestException)
            {
                log.LogInformation("Shelf life for {ItemId} unavailable while reading scan {ScanId}: {Message}", scan.ItemId, scan.ScanId, ex.Message);
            }
        }

        var request = new ReadRequest(FullImagePath(scan), scan.ContentType, scan.DeviceText, BuildParseOptions(scan.SupplierId, shelfLife));
        ReadResult result;
        var timer = System.Diagnostics.Stopwatch.StartNew();
        try
        {
            result = await reader.ReadAsync(request, ct);
            log.LogInformation("Scan {ScanId} read by {Source} in {Ms} ms: {Status} {Expiry}",
                scan.ScanId, result.Source, timer.ElapsedMilliseconds, result.Status, result.Reading?.ExpiryDate);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            log.LogError(ex, "Reader {Reader} failed on scan {ScanId}", reader.Name, scan.ScanId);
            result = new ReadResult(ReaderStatus.Unavailable, reader.Name, null, null, ex.Message);
        }

        scan.ReadAttempts++;
        scan.ReaderStatus = result.Status;
        scan.ReaderSource = result.Source;
        scan.LastError = result.Error;
        scan.ReadAt = clock.GetUtcNow().UtcDateTime;
        if (result.Reading is { } r)
        {
            scan.ExpiryDate = r.ExpiryDate;
            scan.ExpiryPrecision = r.Precision?.ToString();
            scan.ExpiryOrigin = r.Origin?.ToString();
            scan.ManufactureDate = r.ManufactureDate;
            scan.Confidence = r.ExpiryDate is null ? null : r.Confidence;
            scan.AmbiguousDateOrder = r.AmbiguousOrder;
            scan.NotesJson = JsonSerializer.Serialize(r.Notes);
        }
        if (result.RawText is not null) scan.RawText = result.RawText;
        await db.SaveChangesAsync(ct);
    }

    private static string? Clean(string? s) => string.IsNullOrWhiteSpace(s) ? null : s.Trim();
}

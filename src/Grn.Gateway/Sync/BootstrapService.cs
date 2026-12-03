using System.Collections.Concurrent;
using Grn.Gateway.Inventory;
using Microsoft.Extensions.Options;

namespace Grn.Gateway.Sync;

public sealed class SyncOptions
{
    /// <summary>
    /// How long the offline data for the app is reused before the inventory system is asked again.
    /// Every phone asks every 5 minutes; without this, each request costs one inventory call per purchase order.
    /// Posting a receipt clears it at once, so remaining quantities are never stale because of the cache.
    /// </summary>
    public int BootstrapCacheSeconds { get; set; } = 60;

    /// <summary>Inventory calls made at the same time while building it.</summary>
    public int MaxParallelInventoryCalls { get; set; } = 8;
}

/// <summary>
/// Builds the app's offline data (open purchase orders, items, supplier date formats), caches it, and makes
/// concurrent requests share one build instead of each hitting the inventory system.
/// </summary>
public sealed class BootstrapService(
    IServiceScopeFactory scopes,
    IOptions<ExtractionOptions> extraction,
    IOptions<SyncOptions> options,
    TimeProvider clock)
{
    private readonly SemaphoreSlim _build = new(1, 1);
    private BootstrapResponse? _cached;
    private DateTimeOffset _expires;
    private long _version;

    /// <summary>Called whenever stock changes (a receipt is posted).</summary>
    public void Invalidate() => Interlocked.Increment(ref _version);

    public async Task<BootstrapResponse> GetAsync(CancellationToken ct)
    {
        var version = Interlocked.Read(ref _version);
        if (Fresh(version) is { } hit) return hit;

        await _build.WaitAsync(ct);
        try
        {
            version = Interlocked.Read(ref _version);
            if (Fresh(version) is { } built) return built; // another request built it while this one waited

            var result = await BuildAsync(ct);
            // Keep it only if no receipt was posted during the build.
            if (Interlocked.Read(ref _version) == version)
            {
                _cached = result;
                _expires = clock.GetUtcNow().AddSeconds(Math.Max(0, options.Value.BootstrapCacheSeconds));
                _cachedVersion = version;
            }
            return result;
        }
        finally
        {
            _build.Release();
        }
    }

    private long _cachedVersion = -1;

    private BootstrapResponse? Fresh(long version) =>
        _cached is not null && _cachedVersion == version && clock.GetUtcNow() < _expires ? _cached : null;

    private async Task<BootstrapResponse> BuildAsync(CancellationToken ct)
    {
        using var scope = scopes.CreateScope();
        var inventory = scope.ServiceProvider.GetRequiredService<InventoryClient>();
        var parallel = new ParallelOptions
        {
            MaxDegreeOfParallelism = Math.Max(1, options.Value.MaxParallelInventoryCalls),
            CancellationToken = ct
        };

        var suppliers = await inventory.GetSuppliersAsync(ct);

        var summaries = new ConcurrentBag<InvPurchaseOrderSummary>();
        await Parallel.ForEachAsync(suppliers, parallel, async (s, token) =>
        {
            foreach (var po in await inventory.GetPurchaseOrdersAsync(s.Id, "Open", token)) summaries.Add(po);
        });

        var orders = new ConcurrentBag<InvPurchaseOrder>();
        await Parallel.ForEachAsync(summaries, parallel, async (summary, token) =>
        {
            if (await inventory.GetPurchaseOrderAsync(summary.Id, token) is { } po) orders.Add(po);
        });

        var items = new ConcurrentBag<InvItem>();
        await Parallel.ForEachAsync(orders.SelectMany(p => p.Lines).Select(l => l.ItemId).Distinct(), parallel,
            async (itemId, token) =>
            {
                if (await inventory.GetItemAsync(itemId, token) is { } item) items.Add(item);
            });

        var o = extraction.Value;
        var bootstrapSuppliers = suppliers.Select(s => o.Suppliers.TryGetValue(s.Id, out var f)
            ? new BootstrapSupplier(s.Id, s.Code, s.Name, f.DateOrder, true)
            : new BootstrapSupplier(s.Id, s.Code, s.Name, o.DefaultDateOrder, false)).ToList();

        return new BootstrapResponse(
            clock.GetUtcNow().UtcDateTime, o.DefaultDateOrder, o.MinConfidence, bootstrapSuppliers,
            orders.OrderBy(p => p.Id, StringComparer.Ordinal).ToList(),
            items.OrderBy(i => i.Id, StringComparer.Ordinal).ToList());
    }
}

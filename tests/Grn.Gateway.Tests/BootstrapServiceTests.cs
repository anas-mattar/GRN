using System.Net;
using System.Text;
using Grn.Gateway.Inventory;
using Grn.Gateway.Sync;
using Microsoft.Extensions.DependencyInjection;

namespace Grn.Gateway.Tests;

public class BootstrapServiceTests
{
    private sealed class ManualClock : TimeProvider
    {
        public DateTimeOffset Now = new(2026, 12, 4, 0, 0, 0, TimeSpan.Zero);
        public override DateTimeOffset GetUtcNow() => Now;
    }

    /// <summary>A tiny inventory API: 2 suppliers, 1 open PO each. Counts calls; can be slowed down.</summary>
    private sealed class FakeInventory : HttpMessageHandler
    {
        public int Calls;
        public int DelayMs;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Interlocked.Increment(ref Calls);
            if (DelayMs > 0) await Task.Delay(DelayMs, ct);
            var path = request.RequestUri!.AbsolutePath;
            var body = path switch
            {
                "/api/v1/suppliers" => """[{"id":"S1","code":"A","name":"A"},{"id":"S2","code":"B","name":"B"}]""",
                "/api/v1/suppliers/S1/purchase-orders" => """[{"id":"PO-1","number":"PO-1","supplierId":"S1","status":"Open","orderDate":"2026-12-01","lineCount":1,"orderedCartons":5,"receivedCartons":0}]""",
                "/api/v1/suppliers/S2/purchase-orders" => """[{"id":"PO-2","number":"PO-2","supplierId":"S2","status":"Open","orderDate":"2026-12-01","lineCount":1,"orderedCartons":5,"receivedCartons":0}]""",
                "/api/v1/purchase-orders/PO-1" => """{"id":"PO-1","number":"PO-1","supplierId":"S1","status":"Open","orderDate":"2026-12-01","lines":[{"lineId":1,"itemId":"I1","itemSku":"x","itemName":"x","orderedCartons":5,"receivedCartons":0,"remainingCartons":5}]}""",
                "/api/v1/purchase-orders/PO-2" => """{"id":"PO-2","number":"PO-2","supplierId":"S2","status":"Open","orderDate":"2026-12-01","lines":[{"lineId":1,"itemId":"I1","itemSku":"x","itemName":"x","orderedCartons":5,"receivedCartons":0,"remainingCartons":5}]}""",
                "/api/v1/items/I1" => """{"id":"I1","sku":"x","name":"x","unitsPerCarton":1,"shelfLifeDays":365}""",
                _ => null
            };
            return body is null
                ? new HttpResponseMessage(HttpStatusCode.NotFound)
                : new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
        }
    }

    private static (BootstrapService Service, FakeInventory Inventory, ManualClock Clock) Create(int cacheSeconds = 60)
    {
        var inventory = new FakeInventory();
        var services = new ServiceCollection();
        services.AddMemoryCache();
        services.AddScoped(sp => new InventoryClient(
            new HttpClient(inventory, disposeHandler: false) { BaseAddress = new Uri("http://inventory/") },
            sp.GetRequiredService<Microsoft.Extensions.Caching.Memory.IMemoryCache>()));
        var provider = services.BuildServiceProvider();
        var clock = new ManualClock();
        var service = new BootstrapService(
            provider.GetRequiredService<IServiceScopeFactory>(),
            Microsoft.Extensions.Options.Options.Create(new ExtractionOptions()),
            Microsoft.Extensions.Options.Options.Create(new SyncOptions { BootstrapCacheSeconds = cacheSeconds }),
            clock);
        return (service, inventory, clock);
    }

    [Fact]
    public async Task Builds_the_offline_data()
    {
        var (service, inventory, _) = Create();

        var data = await service.GetAsync(CancellationToken.None);

        Assert.Equal(["PO-1", "PO-2"], data.PurchaseOrders.Select(p => p.Id));
        Assert.Single(data.Items); // one distinct item, fetched once
        Assert.Equal(6, inventory.Calls); // suppliers, 2 PO lists, 2 POs, 1 item
    }

    [Fact]
    public async Task Many_phones_at_once_share_one_build()
    {
        var (service, inventory, _) = Create();
        inventory.DelayMs = 50;

        await Task.WhenAll(Enumerable.Range(0, 20).Select(_ => service.GetAsync(CancellationToken.None)));

        Assert.Equal(6, inventory.Calls);
    }

    [Fact]
    public async Task Reused_until_it_expires()
    {
        var (service, inventory, clock) = Create(cacheSeconds: 60);

        await service.GetAsync(CancellationToken.None);
        clock.Now = clock.Now.AddSeconds(59);
        await service.GetAsync(CancellationToken.None);
        Assert.Equal(6, inventory.Calls);

        clock.Now = clock.Now.AddSeconds(2);
        await service.GetAsync(CancellationToken.None);
        Assert.Equal(11, inventory.Calls); // rebuilt; the item comes from InventoryClient's own 10-minute cache
    }

    [Fact]
    public async Task Posting_a_receipt_clears_it()
    {
        var (service, inventory, _) = Create();

        await service.GetAsync(CancellationToken.None);
        service.Invalidate();
        await service.GetAsync(CancellationToken.None);

        Assert.Equal(11, inventory.Calls); // purchase orders fetched again; the item is still cached
    }
}

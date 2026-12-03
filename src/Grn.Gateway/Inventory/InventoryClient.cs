using System.Net;
using System.Net.Http.Json;
using System.Text.Json;
using Microsoft.Extensions.Caching.Memory;

namespace Grn.Gateway.Inventory;

// Mirrors contract/openapi.json of the internal inventory API. Keep in step with the real system.
public sealed record InvSupplier(string Id, string Code, string Name);

public sealed record InvPurchaseOrderSummary(
    string Id, string Number, string SupplierId, string Status, DateOnly OrderDate,
    int LineCount, int OrderedCartons, int ReceivedCartons);

public sealed record InvPurchaseOrderLine(
    int LineId, string ItemId, string ItemSku, string ItemName,
    int OrderedCartons, int ReceivedCartons, int RemainingCartons);

public sealed record InvPurchaseOrder(
    string Id, string Number, string SupplierId, string Status, DateOnly OrderDate, List<InvPurchaseOrderLine> Lines);

public sealed record InvItem(string Id, string Sku, string Name, int UnitsPerCarton, int ShelfLifeDays);

public sealed record InvCreateGrnLine(
    Guid OperationId, string PurchaseOrderId, int LineId, int Cartons, DateOnly ExpiryDate,
    string? LotNumber, DateTimeOffset? CapturedAt, string? ReceivedBy, string? ImageRef);

public sealed record InvGrnLine(string Id, Guid OperationId, int Cartons, int Units, DateOnly ExpiryDate);

public sealed record InvError(string Code, string Message);

/// <summary>Result of posting a GRN line: either created (or replayed) or rejected for a business reason.</summary>
public sealed record GrnPostResult(InvGrnLine? Line, InvError? Rejection)
{
    public bool Succeeded => Line is not null;
}

/// <summary>The inventory system could not be reached or answered with a server error; try again later.</summary>
public sealed class InventoryUnavailableException(string message, Exception? inner = null) : Exception(message, inner);

/// <summary>The inventory system refused a read request for a reason retrying will not fix.</summary>
public sealed class InventoryRequestException(HttpStatusCode status, InvError? error)
    : Exception(error?.Message ?? $"Inventory API returned {(int)status}.")
{
    public HttpStatusCode Status { get; } = status;
    public InvError? Error { get; } = error;
}

public sealed class InventoryClient(HttpClient http, IMemoryCache cache)
{
    private static readonly JsonSerializerOptions Json = JsonSerializerOptions.Web;

    public Task<List<InvSupplier>> GetSuppliersAsync(CancellationToken ct) =>
        GetAsync<List<InvSupplier>>("api/v1/suppliers", ct)!;

    public async Task<List<InvPurchaseOrderSummary>> GetPurchaseOrdersAsync(string supplierId, string? status, CancellationToken ct) =>
        await GetAsync<List<InvPurchaseOrderSummary>>(
            $"api/v1/suppliers/{Uri.EscapeDataString(supplierId)}/purchase-orders" +
            (status is null ? "" : $"?status={Uri.EscapeDataString(status)}"), ct) ?? [];

    /// <summary>Returns null when the purchase order does not exist.</summary>
    public Task<InvPurchaseOrder?> GetPurchaseOrderAsync(string id, CancellationToken ct) =>
        GetAsync<InvPurchaseOrder>($"api/v1/purchase-orders/{Uri.EscapeDataString(id)}", ct, nullOn404: true);

    /// <summary>Item master data changes rarely, so it is cached for 10 minutes. Returns null when not found.</summary>
    public async Task<InvItem?> GetItemAsync(string id, CancellationToken ct)
    {
        if (cache.TryGetValue($"item:{id}", out InvItem? cached)) return cached;
        var item = await GetAsync<InvItem>($"api/v1/items/{Uri.EscapeDataString(id)}", ct, nullOn404: true);
        if (item is not null) cache.Set($"item:{id}", item, TimeSpan.FromMinutes(10));
        return item;
    }

    /// <summary>Idempotent on <see cref="InvCreateGrnLine.OperationId"/>, so it is safe to retry.</summary>
    public async Task<GrnPostResult> CreateGrnLineAsync(InvCreateGrnLine request, CancellationToken ct)
    {
        using var response = await SendAsync(() => http.PostAsJsonAsync("api/v1/grn-lines", request, Json, ct), ct);
        if (response.IsSuccessStatusCode)
        {
            var line = await response.Content.ReadFromJsonAsync<InvGrnLine>(Json, ct)
                       ?? throw new InventoryUnavailableException("Inventory API returned an empty GRN line.");
            return new GrnPostResult(line, null);
        }
        return new GrnPostResult(null, await ReadErrorAsync(response, ct));
    }

    private async Task<T?> GetAsync<T>(string path, CancellationToken ct, bool nullOn404 = false) where T : class
    {
        using var response = await SendAsync(() => http.GetAsync(path, ct), ct);
        if (nullOn404 && response.StatusCode == HttpStatusCode.NotFound) return null;
        if (!response.IsSuccessStatusCode)
            throw new InventoryRequestException(response.StatusCode, await ReadErrorAsync(response, ct));
        return await response.Content.ReadFromJsonAsync<T>(Json, ct);
    }

    /// <summary>Turns network failures, timeouts, 408, 429 and 5xx into <see cref="InventoryUnavailableException"/>.</summary>
    private static async Task<HttpResponseMessage> SendAsync(Func<Task<HttpResponseMessage>> send, CancellationToken ct)
    {
        HttpResponseMessage response;
        try
        {
            response = await send();
        }
        catch (HttpRequestException ex)
        {
            throw new InventoryUnavailableException($"Inventory API unreachable: {ex.Message}", ex);
        }
        catch (TaskCanceledException ex) when (!ct.IsCancellationRequested)
        {
            throw new InventoryUnavailableException("Inventory API timed out.", ex);
        }

        var code = (int)response.StatusCode;
        if (code >= 500 || code is 408 or 429)
        {
            var error = await ReadErrorAsync(response, ct);
            response.Dispose();
            throw new InventoryUnavailableException($"Inventory API returned {code}: {error.Message}");
        }
        return response;
    }

    private static async Task<InvError> ReadErrorAsync(HttpResponseMessage response, CancellationToken ct)
    {
        try
        {
            var error = await response.Content.ReadFromJsonAsync<InvError>(Json, ct);
            if (error?.Code is not null) return error;
        }
        catch (JsonException)
        {
        }
        catch (NotSupportedException)
        {
        }
        return new InvError($"HTTP_{(int)response.StatusCode}", response.ReasonPhrase ?? "Unexpected response.");
    }
}

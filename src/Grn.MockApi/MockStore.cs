namespace Grn.MockApi;

public enum GrnOutcome { Created, Replayed, Failed }

public record GrnResult(GrnOutcome Outcome, GrnLine? Line, int StatusCode, ApiError? Error)
{
    public static GrnResult Fail(int status, string code, string message) =>
        new(GrnOutcome.Failed, null, status, new ApiError(code, message));
}

/// <summary>In-memory data. Everything is lost when the process restarts or /_mock/reset is called.</summary>
public class MockStore
{
    private readonly Lock _gate = new();
    private List<Supplier> _suppliers = [];
    private List<Item> _items = [];
    private List<PurchaseOrder> _orders = [];
    private readonly List<GrnLine> _grnLines = [];
    private int _grnSequence;
    private int _delayMs;
    private int _failNextCount;

    public MockStore() => Reset();

    public void Reset()
    {
        lock (_gate)
        {
            (_suppliers, _items, _orders) = SeedData.Create();
            _grnLines.Clear();
            _grnSequence = 0;
            _delayMs = 0;
            _failNextCount = 0;
        }
    }

    public IReadOnlyList<Supplier> GetSuppliers()
    {
        lock (_gate) return _suppliers.ToList();
    }

    public bool SupplierExists(string id)
    {
        lock (_gate) return _suppliers.Any(s => s.Id == id);
    }

    public IReadOnlyList<PurchaseOrderSummary> GetOrders(string supplierId, PurchaseOrderStatus? status)
    {
        lock (_gate)
        {
            return _orders
                .Where(o => o.SupplierId == supplierId && (status is null || o.Status == status))
                .Select(o => new PurchaseOrderSummary(
                    o.Id, o.Number, o.SupplierId, o.Status, o.OrderDate, o.Lines.Count,
                    o.Lines.Sum(l => l.OrderedCartons), o.Lines.Sum(l => l.ReceivedCartons)))
                .ToList();
        }
    }

    public PurchaseOrder? GetOrder(string id)
    {
        lock (_gate)
        {
            var o = _orders.FirstOrDefault(x => x.Id == id);
            return o is null ? null : Clone(o);
        }
    }

    public Item? GetItem(string id)
    {
        lock (_gate) return _items.FirstOrDefault(i => i.Id == id);
    }

    public IReadOnlyList<GrnLine> GetGrnLines(string? purchaseOrderId)
    {
        lock (_gate)
        {
            return _grnLines
                .Where(g => purchaseOrderId is null || g.PurchaseOrderId == purchaseOrderId)
                .ToList();
        }
    }

    public GrnResult CreateGrnLine(CreateGrnLineRequest r, DateOnly today)
    {
        if (r.OperationId == Guid.Empty)
            return GrnResult.Fail(400, "VALIDATION_ERROR", "operationId is required and must be a non-empty GUID.");
        if (string.IsNullOrWhiteSpace(r.PurchaseOrderId))
            return GrnResult.Fail(400, "VALIDATION_ERROR", "purchaseOrderId is required.");
        if (r.Cartons <= 0)
            return GrnResult.Fail(400, "VALIDATION_ERROR", "cartons must be greater than zero.");
        if (r.ExpiryDate == default)
            return GrnResult.Fail(400, "VALIDATION_ERROR", "expiryDate is required (yyyy-MM-dd).");

        lock (_gate)
        {
            // Idempotency: the same operationId is never applied twice.
            var existing = _grnLines.FirstOrDefault(g => g.OperationId == r.OperationId);
            if (existing is not null)
            {
                var samePayload = existing.PurchaseOrderId == r.PurchaseOrderId
                                  && existing.LineId == r.LineId
                                  && existing.Cartons == r.Cartons
                                  && existing.ExpiryDate == r.ExpiryDate;
                return samePayload
                    ? new GrnResult(GrnOutcome.Replayed, existing, 200, null)
                    : GrnResult.Fail(409, "OPERATION_ID_CONFLICT",
                        "This operationId was already used with different data.");
            }

            var order = _orders.FirstOrDefault(o => o.Id == r.PurchaseOrderId);
            if (order is null)
                return GrnResult.Fail(404, "PO_NOT_FOUND", $"Purchase order '{r.PurchaseOrderId}' was not found.");

            var line = order.Lines.FirstOrDefault(l => l.LineId == r.LineId);
            if (line is null)
                return GrnResult.Fail(404, "LINE_NOT_FOUND", $"Line {r.LineId} was not found in purchase order '{order.Id}'.");

            if (order.Status == PurchaseOrderStatus.Closed)
                return GrnResult.Fail(409, "PO_CLOSED", $"Purchase order '{order.Id}' is closed.");

            if (r.ExpiryDate < today)
                return GrnResult.Fail(422, "EXPIRY_IN_PAST", $"Expiry date {r.ExpiryDate:yyyy-MM-dd} is in the past.");

            if (r.Cartons > line.RemainingCartons)
                return GrnResult.Fail(422, "QUANTITY_EXCEEDS_ORDERED",
                    $"Only {line.RemainingCartons} carton(s) remain on line {line.LineId}; {r.Cartons} were sent.");

            var item = _items.First(i => i.Id == line.ItemId);
            var grn = new GrnLine(
                Id: $"GRN-{++_grnSequence:D6}",
                OperationId: r.OperationId,
                PurchaseOrderId: order.Id,
                LineId: line.LineId,
                ItemId: item.Id,
                Cartons: r.Cartons,
                Units: r.Cartons * item.UnitsPerCarton,
                ExpiryDate: r.ExpiryDate,
                LotNumber: r.LotNumber,
                CapturedAt: r.CapturedAt,
                ReceivedBy: r.ReceivedBy,
                ImageRef: r.ImageRef,
                CreatedAt: DateTimeOffset.UtcNow);

            _grnLines.Add(grn);
            line.ReceivedCartons += r.Cartons;
            if (order.Lines.All(l => l.RemainingCartons == 0))
                order.Status = PurchaseOrderStatus.Closed;

            return new GrnResult(GrnOutcome.Created, grn, 201, null);
        }
    }

    public FaultSettings GetFaults()
    {
        lock (_gate) return new FaultSettings(_delayMs, _failNextCount);
    }

    public FaultSettings SetFaults(FaultSettings f)
    {
        lock (_gate)
        {
            _delayMs = Math.Clamp(f.DelayMs, 0, 60_000);
            _failNextCount = Math.Max(0, f.FailNextCount);
            return new FaultSettings(_delayMs, _failNextCount);
        }
    }

    /// <summary>Returns the delay to apply and whether this call must fail.</summary>
    public (int DelayMs, bool Fail) NextFault()
    {
        lock (_gate)
        {
            var fail = _failNextCount > 0;
            if (fail) _failNextCount--;
            return (_delayMs, fail);
        }
    }

    private static PurchaseOrder Clone(PurchaseOrder o) => new()
    {
        Id = o.Id,
        Number = o.Number,
        SupplierId = o.SupplierId,
        Status = o.Status,
        OrderDate = o.OrderDate,
        Lines = o.Lines.Select(l => new PurchaseOrderLine
        {
            LineId = l.LineId,
            ItemId = l.ItemId,
            ItemSku = l.ItemSku,
            ItemName = l.ItemName,
            OrderedCartons = l.OrderedCartons,
            ReceivedCartons = l.ReceivedCartons
        }).ToList()
    };
}

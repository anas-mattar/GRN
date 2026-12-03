namespace Grn.MockApi;

/// <summary>Fictional sample data. Replace or extend freely; ids are stable so tests can rely on them.</summary>
public static class SeedData
{
    public static (List<Supplier>, List<Item>, List<PurchaseOrder>) Create()
    {
        var suppliers = new List<Supplier>
        {
            new("SUP-001", "ALNOOR", "Al Noor Foods Trading"),
            new("SUP-002", "GREENV", "Green Valley Dairy"),
            new("SUP-003", "PACIFIC", "Pacific Snacks Sdn Bhd"),
        };

        var items = new List<Item>
        {
            new("ITM-1001", "RICE-BAS-5KG", "Basmati Rice 5kg", UnitsPerCarton: 4, ShelfLifeDays: 730),
            new("ITM-1002", "OIL-SUN-1L", "Sunflower Oil 1L", UnitsPerCarton: 12, ShelfLifeDays: 540),
            new("ITM-2001", "MILK-UHT-1L", "UHT Full Cream Milk 1L", UnitsPerCarton: 12, ShelfLifeDays: 270),
            new("ITM-2002", "YOG-PLN-500G", "Plain Yogurt 500g", UnitsPerCarton: 6, ShelfLifeDays: 30),
            new("ITM-3001", "CHIP-SLT-150G", "Salted Potato Chips 150g", UnitsPerCarton: 24, ShelfLifeDays: 180),
            new("ITM-3002", "BISC-CHO-200G", "Chocolate Biscuits 200g", UnitsPerCarton: 36, ShelfLifeDays: 365),
        };

        PurchaseOrderLine Line(int lineId, string itemId, int ordered, int received = 0)
        {
            var item = items.First(i => i.Id == itemId);
            return new PurchaseOrderLine
            {
                LineId = lineId,
                ItemId = item.Id,
                ItemSku = item.Sku,
                ItemName = item.Name,
                OrderedCartons = ordered,
                ReceivedCartons = received
            };
        }

        var orders = new List<PurchaseOrder>
        {
            new()
            {
                Id = "PO-2026-0101", Number = "PO-2026-0101", SupplierId = "SUP-001",
                Status = PurchaseOrderStatus.Open, OrderDate = new DateOnly(2026, 11, 20),
                Lines = [Line(1, "ITM-1001", 50), Line(2, "ITM-1002", 80, received: 20)]
            },
            new()
            {
                Id = "PO-2026-0102", Number = "PO-2026-0102", SupplierId = "SUP-001",
                Status = PurchaseOrderStatus.Closed, OrderDate = new DateOnly(2026, 10, 5),
                Lines = [Line(1, "ITM-1001", 30, received: 30)]
            },
            new()
            {
                Id = "PO-2026-0201", Number = "PO-2026-0201", SupplierId = "SUP-002",
                Status = PurchaseOrderStatus.Open, OrderDate = new DateOnly(2026, 11, 28),
                Lines = [Line(1, "ITM-2001", 100), Line(2, "ITM-2002", 40)]
            },
            new()
            {
                Id = "PO-2026-0301", Number = "PO-2026-0301", SupplierId = "SUP-003",
                Status = PurchaseOrderStatus.Open, OrderDate = new DateOnly(2026, 12, 1),
                Lines = [Line(1, "ITM-3001", 10), Line(2, "ITM-3002", 5)]
            },
        };

        return (suppliers, items, orders);
    }
}

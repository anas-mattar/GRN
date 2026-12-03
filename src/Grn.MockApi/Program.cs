using System.Text.Json.Serialization;
using Grn.MockApi;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddSingleton<MockStore>();
builder.Services.AddOpenApi();
builder.Services.ConfigureHttpJsonOptions(o =>
    o.SerializerOptions.Converters.Add(new JsonStringEnumConverter()));
// The mobile app and middleware are developed on other hosts; the mock accepts any origin.
builder.Services.AddCors(o => o.AddDefaultPolicy(p => p.AllowAnyOrigin().AllowAnyHeader().AllowAnyMethod()));

var app = builder.Build();

app.UseCors();

// Malformed JSON or wrong field types -> the same error body as every other failure.
app.Use(async (ctx, next) =>
{
    try
    {
        await next();
    }
    catch (BadHttpRequestException ex) when (!ctx.Response.HasStarted)
    {
        ctx.Response.StatusCode = StatusCodes.Status400BadRequest;
        await ctx.Response.WriteAsJsonAsync(new ApiError("VALIDATION_ERROR", ex.Message));
    }
});

// Fault simulation: delay and/or fail the next N calls under /api.
app.Use(async (ctx, next) =>
{
    if (ctx.Request.Path.StartsWithSegments("/api"))
    {
        var (delayMs, fail) = ctx.RequestServices.GetRequiredService<MockStore>().NextFault();
        if (delayMs > 0) await Task.Delay(delayMs, ctx.RequestAborted);
        if (fail)
        {
            ctx.Response.StatusCode = StatusCodes.Status503ServiceUnavailable;
            await ctx.Response.WriteAsJsonAsync(new ApiError("SERVICE_UNAVAILABLE", "Simulated outage (mock fault)."));
            return;
        }
    }
    await next();
});

app.MapOpenApi(); // contract at /openapi/v1.json

app.MapGet("/", () => Results.Ok(new
{
    service = "GRN Mock API",
    contract = "/openapi/v1.json",
    note = "In-memory mock of the internal inventory system. POST /_mock/reset restores the seed data."
})).ExcludeFromDescription();

var api = app.MapGroup("/api/v1");

api.MapGet("/suppliers", (MockStore store) => Results.Ok(store.GetSuppliers()))
    .WithName("ListSuppliers").WithTags("Suppliers")
    .WithSummary("List all suppliers.")
    .Produces<IReadOnlyList<Supplier>>();

api.MapGet("/suppliers/{supplierId}/purchase-orders",
        (string supplierId, PurchaseOrderStatus? status, MockStore store) =>
            store.SupplierExists(supplierId)
                ? Results.Ok(store.GetOrders(supplierId, status))
                : Error(404, "SUPPLIER_NOT_FOUND", $"Supplier '{supplierId}' was not found."))
    .WithName("ListPurchaseOrders").WithTags("Purchase orders")
    .WithSummary("List a supplier's purchase orders. Use ?status=Open for orders that can still be received.")
    .Produces<IReadOnlyList<PurchaseOrderSummary>>()
    .Produces<ApiError>(404);

api.MapGet("/purchase-orders/{purchaseOrderId}", (string purchaseOrderId, MockStore store) =>
        store.GetOrder(purchaseOrderId) is { } po
            ? Results.Ok(po)
            : Error(404, "PO_NOT_FOUND", $"Purchase order '{purchaseOrderId}' was not found."))
    .WithName("GetPurchaseOrder").WithTags("Purchase orders")
    .WithSummary("Get one purchase order with its lines (ordered, received and remaining cartons).")
    .Produces<PurchaseOrder>()
    .Produces<ApiError>(404);

api.MapGet("/items/{itemId}", (string itemId, MockStore store) =>
        store.GetItem(itemId) is { } item
            ? Results.Ok(item)
            : Error(404, "ITEM_NOT_FOUND", $"Item '{itemId}' was not found."))
    .WithName("GetItem").WithTags("Items")
    .WithSummary("Get item master data: units per carton and shelf life in days.")
    .Produces<Item>()
    .Produces<ApiError>(404);

api.MapPost("/grn-lines", (CreateGrnLineRequest request, MockStore store, HttpContext ctx) =>
    {
        var result = store.CreateGrnLine(request, DateOnly.FromDateTime(DateTime.Now));
        switch (result.Outcome)
        {
            case GrnOutcome.Created:
                return Results.Created($"/api/v1/grn-lines/{result.Line!.Id}", result.Line);
            case GrnOutcome.Replayed:
                ctx.Response.Headers["Idempotent-Replay"] = "true";
                return Results.Ok(result.Line);
            default:
                return Results.Json(result.Error, statusCode: result.StatusCode);
        }
    })
    .WithName("CreateGrnLine").WithTags("GRN")
    .WithSummary("Receive cartons against a purchase order line and increase stock.")
    .WithDescription(
        "Idempotent on operationId: re-sending the same operationId with the same data returns 200 with the " +
        "original GRN line and the header Idempotent-Replay: true, without increasing stock again. " +
        "Error codes: VALIDATION_ERROR (400), PO_NOT_FOUND / LINE_NOT_FOUND (404), PO_CLOSED / " +
        "OPERATION_ID_CONFLICT (409), EXPIRY_IN_PAST / QUANTITY_EXCEEDS_ORDERED (422), SERVICE_UNAVAILABLE (503).")
    .Produces<GrnLine>(201)
    .Produces<GrnLine>(200)
    .Produces<ApiError>(400)
    .Produces<ApiError>(404)
    .Produces<ApiError>(409)
    .Produces<ApiError>(422)
    .Produces<ApiError>(503);

api.MapGet("/grn-lines", (string? purchaseOrderId, MockStore store) => Results.Ok(store.GetGrnLines(purchaseOrderId)))
    .WithName("ListGrnLines").WithTags("GRN")
    .WithSummary("List GRN lines created so far, optionally filtered by purchase order.")
    .Produces<IReadOnlyList<GrnLine>>();

// ---- Mock controls: not part of the real system's contract ----
var mock = app.MapGroup("/_mock").WithTags("Mock controls (not in the real API)");

mock.MapPost("/reset", (MockStore store) =>
    {
        store.Reset();
        return Results.NoContent();
    })
    .WithName("MockReset")
    .WithSummary("Restore the seed data and clear all GRN lines and fault settings.")
    .Produces(204);

mock.MapGet("/faults", (MockStore store) => Results.Ok(store.GetFaults()))
    .WithName("MockGetFaults")
    .WithSummary("Read the current fault simulation settings.")
    .Produces<FaultSettings>();

mock.MapPut("/faults", (FaultSettings faults, MockStore store) => Results.Ok(store.SetFaults(faults)))
    .WithName("MockSetFaults")
    .WithSummary("Add a delay to every /api call and/or make the next N calls fail with 503.")
    .Produces<FaultSettings>();

app.Run();

static IResult Error(int status, string code, string message) =>
    Results.Json(new ApiError(code, message), statusCode: status);

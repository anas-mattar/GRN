using System.Text.Json;
using Grn.Gateway.Data;
using Grn.Gateway.Extraction;
using Grn.Gateway.Inventory;
using Grn.Gateway.Sync;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

namespace Grn.Gateway.Receipts;

/// <summary>
/// Moves a receipt forward: Received → (server reading, validation) → Queued or PendingReview → Posted.
/// Safe to call repeatedly and from several places (request thread and background worker).
/// </summary>
public sealed class ReceiptProcessor(
    GatewayDb db,
    ScanService scans,
    InventoryClient inventory,
    BootstrapService bootstrap,
    IOptions<ExtractionOptions> extraction,
    IOptions<ValidationOptions> validation,
    IOptions<WorkerOptions> worker,
    TimeProvider clock,
    ILogger<ReceiptProcessor> log)
{
    // Striped locks: one receipt is never processed twice at the same time inside this process.
    private static readonly SemaphoreSlim[] Locks = Enumerable.Range(0, 64).Select(_ => new SemaphoreSlim(1, 1)).ToArray();

    public static IReadOnlyList<ReceiptIssue> ReadIssues(Receipt r) =>
        JsonSerializer.Deserialize<List<ReceiptIssue>>(r.IssuesJson, JsonSerializerOptions.Web) ?? [];

    public async Task ProcessAsync(Guid operationId, CancellationToken ct)
    {
        var gate = Locks[(operationId.GetHashCode() & int.MaxValue) % Locks.Length];
        await gate.WaitAsync(ct);
        try
        {
            db.ChangeTracker.Clear(); // always work on the latest stored state
            var receipt = await db.Receipts.FindAsync([operationId], ct);
            if (receipt is null) return;

            try
            {
                if (receipt.Status == ReceiptStatus.Received)
                    await DecideAsync(receipt, ct);

                if (receipt.Status == ReceiptStatus.Queued)
                    await PostAsync(receipt, ct);
            }
            catch (InventoryUnavailableException ex)
            {
                ScheduleRetry(receipt, ex.Message);
            }
            catch (InventoryRequestException ex)
            {
                var issues = ReadIssues(receipt).ToList();
                issues.Add(Issue("INVENTORY_ERROR", $"{ex.Error?.Code ?? ((int)ex.Status).ToString()}: {ex.Message}"));
                ToReview(receipt, receipt.FinalExpiryDate, issues);
            }

            receipt.UpdatedAt = Now;
            await db.SaveChangesAsync(ct);
        }
        finally
        {
            gate.Release();
        }
    }

    /// <summary>Supervisor approval: optionally corrects the date or cartons, then posts.</summary>
    public async Task<(bool Ok, string? Error)> ApproveAsync(Guid operationId, DateOnly? expiryDate, int? cartons,
        string? reviewedBy, string? note, CancellationToken ct)
    {
        db.ChangeTracker.Clear();
        var receipt = await db.Receipts.FindAsync([operationId], ct);
        if (receipt is null) return (false, "RECEIPT_NOT_FOUND");
        if (receipt.Status != ReceiptStatus.PendingReview) return (false, "NOT_PENDING_REVIEW");

        var final = expiryDate ?? receipt.FinalExpiryDate;
        if (final is null) return (false, "EXPIRY_DATE_REQUIRED");
        if (cartons is <= 0) return (false, "INVALID_CARTONS");

        receipt.FinalExpiryDate = final;
        if (cartons is not null) receipt.Cartons = cartons.Value;
        receipt.ReviewedBy = reviewedBy;
        receipt.ReviewedAt = Now;
        receipt.ReviewNote = note;
        receipt.Status = ReceiptStatus.Queued;
        receipt.NextAttemptAt = null;
        receipt.UpdatedAt = Now;
        await db.SaveChangesAsync(ct);

        await ProcessAsync(operationId, ct);
        return (true, null);
    }

    public async Task<(bool Ok, string? Error)> RejectAsync(Guid operationId, string? reviewedBy, string? reason, CancellationToken ct)
    {
        db.ChangeTracker.Clear();
        var receipt = await db.Receipts.FindAsync([operationId], ct);
        if (receipt is null) return (false, "RECEIPT_NOT_FOUND");
        if (receipt.Status != ReceiptStatus.PendingReview) return (false, "NOT_PENDING_REVIEW");

        receipt.Status = ReceiptStatus.Rejected;
        receipt.ReviewedBy = reviewedBy;
        receipt.ReviewedAt = Now;
        receipt.ReviewNote = reason;
        receipt.NextAttemptAt = null;
        receipt.UpdatedAt = Now;
        await db.SaveChangesAsync(ct);
        return (true, null);
    }

    private async Task DecideAsync(Receipt receipt, CancellationToken ct)
    {
        var po = await inventory.GetPurchaseOrderAsync(receipt.PurchaseOrderId, ct);
        if (po is null)
        {
            ToReview(receipt, null, [Issue("PO_NOT_FOUND", $"Purchase order '{receipt.PurchaseOrderId}' does not exist.")]);
            return;
        }

        var line = po.Lines.FirstOrDefault(l => l.LineId == receipt.LineId);
        if (line is null)
        {
            ToReview(receipt, null, [Issue("LINE_NOT_FOUND", $"Line {receipt.LineId} does not exist in '{po.Id}'.")]);
            return;
        }

        receipt.SupplierId = po.SupplierId;
        receipt.ItemId = line.ItemId;
        var item = await inventory.GetItemAsync(line.ItemId, ct);

        var scan = await db.Scans.FindAsync([receipt.ScanId], ct)
                   ?? throw new InvalidOperationException($"Scan {receipt.ScanId} is missing.");

        // Fill in what the phone may not have sent, so the server reading uses the right template and shelf life.
        scan.SupplierId ??= po.SupplierId;
        scan.ItemId ??= line.ItemId;

        var maxAttempts = extraction.Value.MaxAttempts;
        if (scan.ReaderStatus is ReaderStatus.Pending or ReaderStatus.Unavailable && scan.ReadAttempts < maxAttempts)
            await scans.ExtractAsync(scan, ct);

        // Wait for the server check while it is temporarily unavailable, then decide without it.
        if (scan.ReaderStatus == ReaderStatus.Unavailable && scan.ReadAttempts < maxAttempts)
        {
            ScheduleRetry(receipt, $"Waiting for the server reading: {scan.LastError}");
            return;
        }

        // Compare only with cartons whose date is already accepted, so one unverified reading cannot
        // send every following carton of the line to review.
        var others = await db.Receipts
            .Where(r => r.PurchaseOrderId == receipt.PurchaseOrderId && r.LineId == receipt.LineId
                        && r.OperationId != receipt.OperationId
                        && r.LotNumber == receipt.LotNumber
                        && r.FinalExpiryDate != null
                        && (r.Status == ReceiptStatus.Posted || r.Status == ReceiptStatus.Queued))
            .Select(r => r.FinalExpiryDate!.Value)
            .ToListAsync(ct);

        var decision = ReceiptValidator.Evaluate(
            new ValidationInput(receipt.ConfirmedExpiryDate, scan, item?.ShelfLifeDays, Today, others),
            validation.Value, extraction.Value.MinConfidence);

        receipt.FinalExpiryDate = decision.FinalExpiryDate;
        receipt.IssuesJson = JsonSerializer.Serialize(decision.Issues, JsonSerializerOptions.Web);
        receipt.Status = decision.NeedsReview ? ReceiptStatus.PendingReview : ReceiptStatus.Queued;
        receipt.NextAttemptAt = null;
        receipt.LastError = null;
        receipt.Attempts = 0;
        if (decision.NeedsReview)
            log.LogInformation("Receipt {OperationId} needs review: {Codes}", receipt.OperationId,
                string.Join(", ", decision.Issues.Where(i => i.Severity == IssueSeverity.Review).Select(i => i.Code)));
    }

    private async Task PostAsync(Receipt receipt, CancellationToken ct)
    {
        var result = await inventory.CreateGrnLineAsync(new InvCreateGrnLine(
            receipt.OperationId, receipt.PurchaseOrderId, receipt.LineId, receipt.Cartons, receipt.FinalExpiryDate!.Value,
            receipt.LotNumber, receipt.CapturedAt, receipt.ReceivedBy, $"scans/{receipt.ScanId}"), ct);

        if (result.Succeeded)
        {
            receipt.Status = ReceiptStatus.Posted;
            receipt.GrnLineId = result.Line!.Id;
            bootstrap.Invalidate(); // remaining quantities changed
            receipt.NextAttemptAt = null;
            receipt.LastError = null;
            log.LogInformation("Receipt {OperationId} posted as {GrnLineId}", receipt.OperationId, receipt.GrnLineId);
            return;
        }

        var rejection = result.Rejection!;
        var issues = ReadIssues(receipt).ToList();
        issues.Add(Issue("INVENTORY_REJECTED", $"{rejection.Code}: {rejection.Message}"));
        ToReview(receipt, receipt.FinalExpiryDate, issues);
    }

    private void ToReview(Receipt receipt, DateOnly? final, List<ReceiptIssue> issues)
    {
        receipt.FinalExpiryDate = final;
        receipt.IssuesJson = JsonSerializer.Serialize(issues, JsonSerializerOptions.Web);
        receipt.Status = ReceiptStatus.PendingReview;
        receipt.NextAttemptAt = null;
    }

    private void ScheduleRetry(Receipt receipt, string error)
    {
        receipt.Attempts++;
        receipt.LastError = error;
        var w = worker.Value;
        var delay = Math.Min(w.IntervalSeconds * Math.Pow(2, Math.Min(receipt.Attempts - 1, 10)), w.MaxBackoffSeconds);
        receipt.NextAttemptAt = Now.AddSeconds(delay);
        log.LogWarning("Receipt {OperationId} will be retried in {Delay}s: {Error}", receipt.OperationId, delay, error);
    }

    private static ReceiptIssue Issue(string code, string message) => new(code, IssueSeverity.Review, message);

    private DateTime Now => clock.GetUtcNow().UtcDateTime;
    private DateOnly Today => DateOnly.FromDateTime(clock.GetLocalNow().DateTime);
}

/// <summary>Retries receipts that are waiting for the server reading or for the inventory system.</summary>
public sealed class ReceiptWorker(IServiceScopeFactory scopes, IOptions<WorkerOptions> options, TimeProvider clock, ILogger<ReceiptWorker> log)
    : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(Math.Max(1, options.Value.IntervalSeconds)), clock);
        do
        {
            try
            {
                await RunOnceAsync(stoppingToken);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                log.LogError(ex, "Receipt worker pass failed");
            }
        } while (await timer.WaitForNextTickAsync(stoppingToken));
    }

    public async Task RunOnceAsync(CancellationToken ct)
    {
        using var scope = scopes.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<GatewayDb>();
        var now = clock.GetUtcNow().UtcDateTime;
        var due = await db.Receipts
            .Where(r => (r.Status == ReceiptStatus.Received || r.Status == ReceiptStatus.Queued)
                        && (r.NextAttemptAt == null || r.NextAttemptAt <= now))
            .OrderBy(r => r.CreatedAt)
            .Select(r => r.OperationId)
            .Take(50)
            .ToListAsync(ct);

        var processor = scope.ServiceProvider.GetRequiredService<ReceiptProcessor>();
        foreach (var id in due)
            await processor.ProcessAsync(id, ct);
    }
}

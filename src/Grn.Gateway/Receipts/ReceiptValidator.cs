using Grn.Gateway.Data;

namespace Grn.Gateway.Receipts;

public static class IssueSeverity
{
    /// <summary>Blocks automatic posting: a supervisor must approve or reject.</summary>
    public const string Review = "Review";
    /// <summary>Recorded for the audit trail only.</summary>
    public const string Info = "Info";
}

public sealed record ReceiptIssue(string Code, string Severity, string Message);

public sealed record ValidationInput(
    DateOnly? ConfirmedExpiryDate,
    Scan Scan,
    int? ShelfLifeDays,
    DateOnly Today,
    // Expiry dates of accepted (posted or queued) receipts on the same PO line and lot.
    IReadOnlyCollection<DateOnly> OtherDatesInBatch);

public sealed record ValidationDecision(DateOnly? FinalExpiryDate, IReadOnlyList<ReceiptIssue> Issues)
{
    public bool NeedsReview => Issues.Any(i => i.Severity == IssueSeverity.Review);
}

/// <summary>Decides which expiry date to use and whether a receipt can be posted without a supervisor.</summary>
public static class ReceiptValidator
{
    public static ValidationDecision Evaluate(ValidationInput input, ValidationOptions rules, double minConfidence)
    {
        var issues = new List<ReceiptIssue>();
        var scan = input.Scan;
        var server = scan.ReaderStatus == ReaderStatus.Read ? scan.ExpiryDate : null;
        var confirmed = input.ConfirmedExpiryDate;

        if (confirmed is not null && server is not null && confirmed != server)
            issues.Add(Review("READING_MISMATCH",
                $"The phone read {confirmed:yyyy-MM-dd} but the server read {server:yyyy-MM-dd}."));

        var final = confirmed ?? server;
        if (final is null)
        {
            issues.Add(Review("NO_EXPIRY_DATE", "No expiry date could be read from the photo."));
            return new ValidationDecision(null, issues);
        }

        var finalIsServerReading = final == server;
        if (finalIsServerReading)
        {
            if (scan.Confidence is { } c && c < minConfidence)
                issues.Add(Review("LOW_CONFIDENCE", $"The server reading has low confidence ({c:0.00})."));
            if (scan.AmbiguousDateOrder)
                issues.Add(Review("AMBIGUOUS_DATE_ORDER",
                    "Day and month could be swapped and the supplier's date format is not configured."));
            if (scan.ExpiryOrigin == nameof(Extraction.ExpiryOrigin.DerivedFromManufacture))
                issues.Add(Info("DERIVED_FROM_MANUFACTURE",
                    $"No expiry printed; derived from manufacture date {scan.ManufactureDate:yyyy-MM-dd} and the item's shelf life."));
        }
        else if (server is null)
        {
            issues.Add(Info("SERVER_CHECK_UNAVAILABLE", scan.ReaderStatus switch
            {
                ReaderStatus.NotFound => "The server could not find a date on the photo; the phone's reading was used.",
                _ => $"The server could not read the photo ({scan.LastError ?? scan.ReaderStatus.ToString()}); the phone's reading was used."
            }));
        }

        var today = input.Today;
        if (final < today)
        {
            issues.Add(Review("EXPIRED", $"Expiry date {final:yyyy-MM-dd} is in the past."));
        }
        else if (input.ShelfLifeDays is > 0 and var shelfLife)
        {
            var latestPlausible = today.AddDays((int)Math.Ceiling(shelfLife * (1 + rules.ShelfLifeTolerancePercent / 100)));
            if (final > latestPlausible)
                issues.Add(Review("BEYOND_SHELF_LIFE",
                    $"Expiry {final:yyyy-MM-dd} is later than today plus the item's {shelfLife}-day shelf life; it may be misread."));

            if (rules.MinRemainingShelfLifePercent > 0)
            {
                var remaining = final.Value.DayNumber - today.DayNumber;
                var minimum = shelfLife * rules.MinRemainingShelfLifePercent / 100;
                if (remaining < minimum)
                    issues.Add(Review("SHORT_SHELF_LIFE",
                        $"Only {remaining} days of shelf life remain; the minimum to accept is {Math.Ceiling(minimum)}."));
            }
        }

        if (rules.ReviewOnBatchMismatch)
        {
            var others = input.OtherDatesInBatch.Where(d => d != final).Distinct().OrderBy(d => d).ToList();
            if (others.Count > 0)
                issues.Add(Review("BATCH_MISMATCH",
                    $"Other cartons of this PO line and lot have {string.Join(", ", others.Select(d => d.ToString("yyyy-MM-dd")))}."));
        }

        return new ValidationDecision(final, issues);
    }

    private static ReceiptIssue Review(string code, string message) => new(code, IssueSeverity.Review, message);
    private static ReceiptIssue Info(string code, string message) => new(code, IssueSeverity.Info, message);
}

using Grn.Gateway.Data;
using Grn.Gateway.Receipts;

namespace Grn.Gateway.Tests;

public class ReceiptValidatorTests
{
    private static readonly DateOnly Today = new(2026, 12, 3);
    private static readonly ValidationOptions Rules = new();

    private static Scan ScanRead(DateOnly? expiry, double confidence = 0.95, bool ambiguous = false, string origin = "Printed") => new()
    {
        ImagePath = "x.jpg",
        ContentType = "image/jpeg",
        ReaderStatus = expiry is null ? ReaderStatus.NotFound : ReaderStatus.Read,
        ExpiryDate = expiry,
        Confidence = expiry is null ? null : confidence,
        AmbiguousDateOrder = ambiguous,
        ExpiryOrigin = expiry is null ? null : origin
    };

    private static ValidationDecision Evaluate(DateOnly? confirmed, Scan scan, int? shelfLife = 365,
        DateOnly[]? others = null, ValidationOptions? rules = null) =>
        ReceiptValidator.Evaluate(new ValidationInput(confirmed, scan, shelfLife, Today, others ?? []), rules ?? Rules, 0.7);

    private static string[] ReviewCodes(ValidationDecision d) =>
        d.Issues.Where(i => i.Severity == IssueSeverity.Review).Select(i => i.Code).ToArray();

    [Fact]
    public void Matching_readings_are_posted()
    {
        var d = Evaluate(new DateOnly(2027, 5, 12), ScanRead(new DateOnly(2027, 5, 12)));
        Assert.False(d.NeedsReview);
        Assert.Equal(new DateOnly(2027, 5, 12), d.FinalExpiryDate);
    }

    [Fact]
    public void Phone_and_server_disagree()
    {
        var d = Evaluate(new DateOnly(2027, 12, 5), ScanRead(new DateOnly(2027, 5, 12)));
        Assert.Contains("READING_MISMATCH", ReviewCodes(d));
        Assert.Equal(new DateOnly(2027, 12, 5), d.FinalExpiryDate);
    }

    [Fact]
    public void Server_reading_alone_is_used_when_the_phone_read_nothing()
    {
        var d = Evaluate(null, ScanRead(new DateOnly(2027, 5, 12)));
        Assert.False(d.NeedsReview);
        Assert.Equal(new DateOnly(2027, 5, 12), d.FinalExpiryDate);
    }

    [Fact]
    public void Nothing_read_anywhere()
    {
        var d = Evaluate(null, ScanRead(null));
        Assert.Equal(["NO_EXPIRY_DATE"], ReviewCodes(d));
        Assert.Null(d.FinalExpiryDate);
    }

    [Fact]
    public void Low_confidence_server_reading()
    {
        var d = Evaluate(null, ScanRead(new DateOnly(2027, 5, 12), confidence: 0.5));
        Assert.Contains("LOW_CONFIDENCE", ReviewCodes(d));
    }

    [Fact]
    public void Ambiguous_day_and_month()
    {
        var d = Evaluate(null, ScanRead(new DateOnly(2027, 4, 3), ambiguous: true));
        Assert.Contains("AMBIGUOUS_DATE_ORDER", ReviewCodes(d));
    }

    [Fact]
    public void Expired_carton()
    {
        var d = Evaluate(new DateOnly(2026, 11, 1), ScanRead(new DateOnly(2026, 11, 1)));
        Assert.Contains("EXPIRED", ReviewCodes(d));
    }

    [Fact]
    public void Expiry_far_beyond_the_shelf_life_is_suspicious()
    {
        var d = Evaluate(null, ScanRead(new DateOnly(2027, 12, 1)), shelfLife: 30);
        Assert.Contains("BEYOND_SHELF_LIFE", ReviewCodes(d));
    }

    [Fact]
    public void Minimum_remaining_shelf_life_when_enabled()
    {
        var rules = new ValidationOptions { MinRemainingShelfLifePercent = 50 };
        var d = Evaluate(null, ScanRead(Today.AddDays(100)), shelfLife: 365, rules: rules);
        Assert.Contains("SHORT_SHELF_LIFE", ReviewCodes(d));
    }

    [Fact]
    public void Different_date_from_the_rest_of_the_batch()
    {
        var d = Evaluate(null, ScanRead(new DateOnly(2027, 5, 12)), others: [new DateOnly(2027, 5, 20)]);
        Assert.Contains("BATCH_MISMATCH", ReviewCodes(d));
    }

    [Fact]
    public void Server_unavailable_is_recorded_but_does_not_block()
    {
        var scan = ScanRead(null);
        scan.ReaderStatus = ReaderStatus.Unavailable;
        var d = Evaluate(new DateOnly(2027, 5, 12), scan);
        Assert.False(d.NeedsReview);
        Assert.Contains(d.Issues, i => i.Code == "SERVER_CHECK_UNAVAILABLE");
    }

    [Fact]
    public void Derived_date_is_recorded_but_does_not_block()
    {
        var d = Evaluate(null, ScanRead(new DateOnly(2027, 5, 12), confidence: 0.75, origin: "DerivedFromManufacture"));
        Assert.False(d.NeedsReview);
        Assert.Contains(d.Issues, i => i.Code == "DERIVED_FROM_MANUFACTURE");
    }
}

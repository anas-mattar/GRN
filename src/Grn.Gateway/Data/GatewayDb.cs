using Microsoft.EntityFrameworkCore;

namespace Grn.Gateway.Data;

public enum ReaderStatus
{
    /// <summary>Not read yet.</summary>
    Pending,
    /// <summary>An expiry date was found.</summary>
    Read,
    /// <summary>The reader worked but found no expiry date.</summary>
    NotFound,
    /// <summary>Temporary problem (network, rate limit, no reader); will be retried.</summary>
    Unavailable,
    /// <summary>Permanent problem with this photo (e.g. too large, rejected by the model).</summary>
    Failed
}

public enum ReceiptStatus
{
    /// <summary>Stored; waiting for the server reading or for the inventory system to answer.</summary>
    Received,
    /// <summary>Needs a supervisor: see the receipt's issues.</summary>
    PendingReview,
    /// <summary>Approved; waiting to be posted to the inventory system.</summary>
    Queued,
    /// <summary>GRN line created and stock increased.</summary>
    Posted,
    /// <summary>Rejected by a supervisor; never posted.</summary>
    Rejected
}

/// <summary>A carton photo and what the server read from it.</summary>
public class Scan
{
    public Guid ScanId { get; set; }
    public string? SupplierId { get; set; }
    public string? ItemId { get; set; }
    public required string ImagePath { get; set; }
    public required string ContentType { get; set; }
    public long SizeBytes { get; set; }

    /// <summary>OCR text produced on the phone, if any.</summary>
    public string? DeviceText { get; set; }

    public ReaderStatus ReaderStatus { get; set; } = ReaderStatus.Pending;
    public string? ReaderSource { get; set; }
    public DateOnly? ExpiryDate { get; set; }
    public string? ExpiryPrecision { get; set; }
    public string? ExpiryOrigin { get; set; }
    public DateOnly? ManufactureDate { get; set; }
    public double? Confidence { get; set; }
    public bool AmbiguousDateOrder { get; set; }
    public string? RawText { get; set; }
    public string NotesJson { get; set; } = "[]";
    public int ReadAttempts { get; set; }
    public string? LastError { get; set; }
    public DateTime CreatedAt { get; set; }
    public DateTime? ReadAt { get; set; }
}

/// <summary>One receiving operation: cartons of one PO line with one expiry date. Keyed by the client's operation id.</summary>
public class Receipt
{
    public Guid OperationId { get; set; }
    public Guid ScanId { get; set; }
    public required string PurchaseOrderId { get; set; }
    public int LineId { get; set; }
    public string? SupplierId { get; set; }
    public string? ItemId { get; set; }
    public int Cartons { get; set; }

    /// <summary>The date shown to the worker and confirmed (from the phone's OCR offline, or from the server online).</summary>
    public DateOnly? ConfirmedExpiryDate { get; set; }
    public string? ConfirmedSource { get; set; }

    public string? LotNumber { get; set; }
    public DateTimeOffset? CapturedAt { get; set; }
    public string? ReceivedBy { get; set; }

    public DateOnly? FinalExpiryDate { get; set; }
    public ReceiptStatus Status { get; set; } = ReceiptStatus.Received;
    public string IssuesJson { get; set; } = "[]";
    public string? GrnLineId { get; set; }

    public int Attempts { get; set; }
    public string? LastError { get; set; }
    public DateTime? NextAttemptAt { get; set; }

    public string? ReviewedBy { get; set; }
    public DateTime? ReviewedAt { get; set; }
    public string? ReviewNote { get; set; }

    public DateTime CreatedAt { get; set; }
    public DateTime UpdatedAt { get; set; }
}

public class GatewayDb(DbContextOptions<GatewayDb> options) : DbContext(options)
{
    public DbSet<Scan> Scans => Set<Scan>();
    public DbSet<Receipt> Receipts => Set<Receipt>();

    protected override void OnModelCreating(ModelBuilder b)
    {
        b.Entity<Scan>(e =>
        {
            e.HasKey(x => x.ScanId);
            e.Property(x => x.ReaderStatus).HasConversion<string>();
        });

        b.Entity<Receipt>(e =>
        {
            e.HasKey(x => x.OperationId);
            e.Property(x => x.Status).HasConversion<string>();
            e.HasIndex(x => new { x.Status, x.NextAttemptAt });
            e.HasIndex(x => new { x.PurchaseOrderId, x.LineId });
            e.HasIndex(x => x.ScanId);
        });
    }
}

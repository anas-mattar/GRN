using Grn.Gateway.Extraction;

namespace Grn.Gateway.Tests;

public class ExpiryParserTests
{
    private static readonly DateOnly Today = new(2026, 12, 3);

    private static ParseOptions Dmy(int? shelfLife = null) =>
        new() { Order = DateOrder.DMY, OrderKnown = true, ShelfLifeDays = shelfLife, Today = Today };

    private static DateOnly D(int y, int m, int d) => new(y, m, d);

    [Theory]
    [InlineData("EXP 12/05/2027", 2027, 5, 12)]
    [InlineData("EXP: 12.05.27", 2027, 5, 12)]
    [InlineData("Exp Date 12-05-2027", 2027, 5, 12)]
    [InlineData("EXP12/05/2027", 2027, 5, 12)]
    [InlineData("BEST BEFORE 31 DEC 2027", 2027, 12, 31)]
    [InlineData("BB 2027-11-30", 2027, 11, 30)]
    [InlineData("USE BY 20270512", 2027, 5, 12)]
    [InlineData("EXP 25/12/2027", 2027, 12, 25)]
    [InlineData("TARIKH LUPUT: 15 OGOS 2027", 2027, 8, 15)]
    [InlineData("LUPUT 01 MAC 2028", 2028, 3, 1)]
    [InlineData("تاريخ الانتهاء: 12/05/2027", 2027, 5, 12)]
    [InlineData("EXP MAY 12, 2027", 2027, 5, 12)]
    [InlineData("EXP 12 / 05 / 2027", 2027, 5, 12)]
    public void Reads_labeled_expiry(string text, int y, int m, int d)
    {
        var r = ExpiryParser.Parse(text, Dmy());
        Assert.Equal(D(y, m, d), r.ExpiryDate);
        Assert.Equal(ExpiryOrigin.Printed, r.Origin);
        Assert.True(r.Confidence >= 0.9, $"confidence {r.Confidence}");
    }

    [Theory]
    [InlineData("EXP: MAY 2027", 2027, 5, 31)]
    [InlineData("EXP 05/2027", 2027, 5, 31)]
    [InlineData("EXP 02/28", 2028, 2, 29)]
    [InlineData("BB 2027-06", 2027, 6, 30)]
    public void Month_only_dates_use_the_last_day_of_the_month(string text, int y, int m, int d)
    {
        var r = ExpiryParser.Parse(text, Dmy());
        Assert.Equal(D(y, m, d), r.ExpiryDate);
        Assert.Equal(DatePrecision.Month, r.Precision);
    }

    [Fact]
    public void Picks_expiry_over_manufacture()
    {
        var r = ExpiryParser.Parse("MFG 01/06/2026\nEXP 01/06/2028", Dmy());
        Assert.Equal(D(2028, 6, 1), r.ExpiryDate);
        Assert.Equal(D(2026, 6, 1), r.ManufactureDate);
    }

    [Fact]
    public void Manufacture_label_is_not_taken_from_the_previous_date()
    {
        var r = ExpiryParser.Parse("PROD 10/10/2026 EXP 10/10/2027", Dmy());
        Assert.Equal(D(2027, 10, 10), r.ExpiryDate);
        Assert.Equal(D(2026, 10, 10), r.ManufactureDate);
    }

    [Fact]
    public void Two_unlabeled_dates_take_the_later_as_expiry()
    {
        var r = ExpiryParser.Parse("12.05.26 15.05.28", Dmy());
        Assert.Equal(D(2028, 5, 15), r.ExpiryDate);
        Assert.Equal(D(2026, 5, 12), r.ManufactureDate);
        Assert.Equal(ExpiryOrigin.Inferred, r.Origin);
        Assert.True(r.Confidence < 0.9);
    }

    [Fact]
    public void Derives_expiry_from_manufacture_and_shelf_life()
    {
        var r = ExpiryParser.Parse("MFG 12/01/2026", Dmy(shelfLife: 365));
        Assert.Equal(D(2027, 1, 12), r.ExpiryDate);
        Assert.Equal(ExpiryOrigin.DerivedFromManufacture, r.Origin);
        Assert.True(r.Confidence >= 0.7, "a labeled MFG date with known shelf life should not need review");
    }

    [Fact]
    public void Manufacture_only_without_shelf_life_gives_no_expiry()
    {
        var r = ExpiryParser.Parse("MFG 12/01/2026", Dmy());
        Assert.Null(r.ExpiryDate);
        Assert.Equal(D(2026, 1, 12), r.ManufactureDate);
    }

    [Fact]
    public void A_single_past_unlabeled_date_is_treated_as_manufacture()
    {
        var r = ExpiryParser.Parse("01/03/2026", Dmy(shelfLife: 540));
        Assert.Equal(D(2026, 3, 1), r.ManufactureDate);
        Assert.Equal(D(2026, 3, 1).AddDays(540), r.ExpiryDate);
        Assert.True(r.Confidence < 0.7, "a guessed manufacture date should go to review");
    }

    [Fact]
    public void Swappable_day_and_month_is_flagged_when_the_supplier_format_is_unknown()
    {
        var r = ExpiryParser.Parse("EXP 03/04/27", new ParseOptions { Today = Today });
        Assert.Equal(D(2027, 4, 3), r.ExpiryDate);
        Assert.True(r.AmbiguousOrder);
        Assert.True(r.Confidence < 0.8);
    }

    [Fact]
    public void Supplier_template_resolves_day_and_month()
    {
        var r = ExpiryParser.Parse("EXP 03/04/27", new ParseOptions { Order = DateOrder.MDY, OrderKnown = true, Today = Today });
        Assert.Equal(D(2027, 3, 4), r.ExpiryDate);
        Assert.False(r.AmbiguousOrder);
    }

    [Fact]
    public void Printed_format_hint_resolves_day_and_month()
    {
        var r = ExpiryParser.Parse("EXP (MM/DD/YY): 03/04/27", new ParseOptions { Today = Today });
        Assert.Equal(D(2027, 3, 4), r.ExpiryDate);
        Assert.False(r.AmbiguousOrder);
    }

    [Fact]
    public void Day_greater_than_12_is_not_ambiguous()
    {
        var r = ExpiryParser.Parse("EXP 25/04/27", new ParseOptions { Today = Today });
        Assert.Equal(D(2027, 4, 25), r.ExpiryDate);
        Assert.False(r.AmbiguousOrder);
    }

    [Fact]
    public void Fixes_letter_O_read_instead_of_zero()
    {
        var r = ExpiryParser.Parse("EXP 1O/O6/2O27", Dmy());
        Assert.Equal(D(2027, 6, 10), r.ExpiryDate);
    }

    [Fact]
    public void Does_not_turn_product_text_into_digits()
    {
        Assert.Equal("SUNFLOWER OIL 1L EXP 10/06/2027", ExpiryParser.Normalize("Sunflower Oil 1L EXP 10/06/2027"));
    }

    [Fact]
    public void Ignores_lot_numbers_that_look_like_dates()
    {
        var r = ExpiryParser.Parse("LOT 240512\nEXP 12/12/2027", Dmy());
        Assert.Equal(D(2027, 12, 12), r.ExpiryDate);
        Assert.Single(r.Candidates);
    }

    [Fact]
    public void Accepts_compact_six_digit_date_next_to_a_label()
    {
        var r = ExpiryParser.Parse("EXP 120527", Dmy());
        Assert.Equal(D(2027, 5, 12), r.ExpiryDate);
    }

    [Fact]
    public void Invalid_calendar_date_is_ignored()
    {
        var r = ExpiryParser.Parse("EXP 31/02/2027", Dmy());
        Assert.Null(r.ExpiryDate);
    }

    [Theory]
    [InlineData("")]
    [InlineData("NET WT 500G")]
    [InlineData("KEEP REFRIGERATED")]
    public void No_date_gives_no_expiry(string text)
    {
        var r = ExpiryParser.Parse(text, Dmy());
        Assert.Null(r.ExpiryDate);
        Assert.Equal(0, r.Confidence);
    }

    // Real carton (Snickers): labels as column headings, dates on the line below in the same order.
    [Theory]
    [InlineData("BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY)\nLOT15/08/2027 16/08/2026 18:05")]
    [InlineData("BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY) LOT15/08/2027 16/08/2026 18:05")]
    [InlineData("BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY)\nL0T15/08/2027\n16/08/2026\n18:05")]
    // What the server OCR actually read from the photo: the two dates run together.
    [InlineData("SNICKER\nPEANUTS, CARAMEL AND SOFT NOUGAT COVERED IN MILK CHO\n8 x(24x 51gBARS)\nBEST BEFORE (DD/MM/YYYY)/PRODUCTION DATE (DD/MM/YYYY)\nLOT15/08/202716/08/2026 18:05")]
    public void Column_headings_with_dates_below(string text)
    {
        var r = ExpiryParser.Parse(text, new ParseOptions { Today = Today, ShelfLifeDays = 730 });

        Assert.Equal(D(2027, 8, 15), r.ExpiryDate);
        Assert.Equal(D(2026, 8, 16), r.ManufactureDate);
        Assert.NotEqual(ExpiryOrigin.DerivedFromManufacture, r.Origin);
        Assert.False(r.AmbiguousOrder); // the carton prints DD/MM/YYYY
    }

    [Fact]
    public void Headings_matched_to_dates_in_order()
    {
        var r = ExpiryParser.Parse("MFG DATE   EXP DATE\n01/06/2026 01/06/2028", Dmy(shelfLife: 365));

        Assert.Equal(D(2028, 6, 1), r.ExpiryDate);
        Assert.Equal(D(2026, 6, 1), r.ManufactureDate);
        Assert.Equal(ExpiryOrigin.Printed, r.Origin);
    }

    [Fact]
    public void Swapped_labels_are_corrected()
    {
        var r = ExpiryParser.Parse("BEST BEFORE / PRODUCTION DATE\n16/08/2026 15/08/2027", Dmy(shelfLife: 730));

        Assert.Equal(D(2027, 8, 15), r.ExpiryDate);
        Assert.Equal(D(2026, 8, 16), r.ManufactureDate);
    }

    [Fact]
    public void A_future_manufacture_date_is_not_used_to_derive_expiry()
    {
        var r = ExpiryParser.Parse("MFG 15/08/2027", Dmy(shelfLife: 730));

        Assert.NotEqual(D(2029, 8, 14), r.ExpiryDate);
        Assert.Null(r.ManufactureDate);
    }
}

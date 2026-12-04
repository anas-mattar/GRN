using System.Text;
using System.Text.RegularExpressions;

namespace Grn.Gateway.Extraction;

public enum DateOrder { DMY, MDY, YMD }

public enum DateLabel { None, Expiry, Manufacture }

public enum DatePrecision { Day, Month }

/// <summary>Where the expiry date came from.</summary>
public enum ExpiryOrigin
{
    /// <summary>Printed next to an expiry keyword (EXP, BEST BEFORE, LUPUT, انتهاء...).</summary>
    Printed,
    /// <summary>Printed without a keyword; chosen by position (e.g. the later of two dates).</summary>
    Inferred,
    /// <summary>Not printed: manufacture date plus the item's shelf life.</summary>
    DerivedFromManufacture
}

/// <summary>A date found in the text. For month-only dates, <see cref="Date"/> is the last day of the month.</summary>
public sealed record DateCandidate(
    DateOnly Date, DateLabel Label, DatePrecision Precision, string Text, bool AmbiguousOrder, int Index)
{
    /// <summary>Month-only manufacture dates count from the first day of the month (the conservative choice).</summary>
    public DateOnly AsManufactureDate => Precision == DatePrecision.Month ? new DateOnly(Date.Year, Date.Month, 1) : Date;
}

public sealed record ParseOptions
{
    /// <summary>Order of day, month and year in numeric dates such as 03/04/27.</summary>
    public DateOrder Order { get; init; } = DateOrder.DMY;

    /// <summary>True when <see cref="Order"/> comes from the supplier's template rather than a default guess.</summary>
    public bool OrderKnown { get; init; }

    /// <summary>Item shelf life, used to derive an expiry date when only a manufacture date is printed.</summary>
    public int? ShelfLifeDays { get; init; }

    public DateOnly Today { get; init; } = DateOnly.FromDateTime(DateTime.Today);
}

public sealed record ParsedExpiry(
    DateOnly? ExpiryDate,
    DatePrecision? Precision,
    ExpiryOrigin? Origin,
    DateOnly? ManufactureDate,
    double Confidence,
    bool AmbiguousOrder,
    IReadOnlyList<DateCandidate> Candidates,
    IReadOnlyList<string> Notes);

/// <summary>
/// Extracts an expiry date from OCR text printed on a carton. Deterministic and dependency-free so the
/// same rules can be ported to the mobile app for offline reading.
/// </summary>
public static class ExpiryParser
{
    private const string MonthNames =
        "JANUARY|JANUARI|JAN|FEBRUARY|FEBRUARI|FEB|MARCH|MAC|MAR|APRIL|APR|MAY|MEI|JUNE|JUN|JULY|JULAI|JUL|" +
        "AUGUST|OGOS|OGO|AUG|SEPTEMBER|SEPT|SEP|OCTOBER|OKTOBER|OCT|OKT|NOVEMBER|NOV|DECEMBER|DISEMBER|DEC|DIS";

    private static readonly Dictionary<string, int> MonthNumbers = new()
    {
        ["JAN"] = 1, ["JANUARY"] = 1, ["JANUARI"] = 1,
        ["FEB"] = 2, ["FEBRUARY"] = 2, ["FEBRUARI"] = 2,
        ["MAR"] = 3, ["MARCH"] = 3, ["MAC"] = 3,
        ["APR"] = 4, ["APRIL"] = 4,
        ["MAY"] = 5, ["MEI"] = 5,
        ["JUN"] = 6, ["JUNE"] = 6,
        ["JUL"] = 7, ["JULY"] = 7, ["JULAI"] = 7,
        ["AUG"] = 8, ["AUGUST"] = 8, ["OGO"] = 8, ["OGOS"] = 8,
        ["SEP"] = 9, ["SEPT"] = 9, ["SEPTEMBER"] = 9,
        ["OCT"] = 10, ["OCTOBER"] = 10, ["OKT"] = 10, ["OKTOBER"] = 10,
        ["NOV"] = 11, ["NOVEMBER"] = 11,
        ["DEC"] = 12, ["DECEMBER"] = 12, ["DIS"] = 12, ["DISEMBER"] = 12,
    };

    // English, Malay and Arabic labels. Text is upper-cased before matching.
    private static readonly Regex ExpiryKeyword = new(
        @"(?<![A-Z])(?:EXP(?:IRY|IRES|IRATION|IRE)?(?:\s*DATE)?|E\.X\.P|BEST\s*BEFORE(?:\s*END)?|BEST\s*BY|BBE|B\.B|BB|" +
        @"USE\s*BY|USE\s*BEFORE|ED|TARIKH\s*LUPUT|LUPUT|GUNA\s*SEBELUM)(?![A-Z])" +
        @"|انتهاء|الانتهاء|ينتهي|صالح\s*(?:حتى|لغاية)|الصلاحية",
        RegexOptions.Compiled);

    private static readonly Regex ManufactureKeyword = new(
        @"(?<![A-Z])(?:MFG(?:\s*DATE)?|MFD|MANUFACTURED(?:\s*ON)?|MANUFACTURE(?:\s*DATE)?|MANUF|PROD(?:UCTION|UCED)?(?:\s*DATE)?|" +
        @"PRD|PD|PKD|PACKED(?:\s*ON)?|PACKING\s*DATE|MF|DOM|TARIKH\s*(?:DIBUAT|PENGELUARAN|KILANG|BUAT)|DIBUAT)(?![A-Z])" +
        @"|إنتاج|انتاج|الإنتاج|الانتاج|تاريخ\s*الصنع",
        RegexOptions.Compiled);

    // A printed format hint such as "EXP (DD/MM/YY)" fixes the order for this label.
    private static readonly Regex HintDmy = new(@"(?<![A-Z])DD[./\-]?MM[./\-]?(?:YY){1,2}(?![A-Z])", RegexOptions.Compiled);
    private static readonly Regex HintMdy = new(@"(?<![A-Z])MM[./\-]?DD[./\-]?(?:YY){1,2}(?![A-Z])", RegexOptions.Compiled);
    private static readonly Regex HintYmd = new(@"(?<![A-Z])(?:YY){1,2}[./\-]?MM[./\-]?DD(?![A-Z])", RegexOptions.Compiled);

    private static readonly Regex Ymd = new(@"(?<!\d)(?<y>20\d{2})(?<s>[./\- ])(?<a>\d{1,2})\k<s>(?<b>\d{1,2})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex Numeric3 = new(@"(?<!\d)(?<a>\d{1,2})(?<s>[./\- ])(?<b>\d{1,2})\k<s>(?<c>\d{4}|\d{2})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex Compact8 = new(@"(?<!\d)(?<d>\d{8})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex DayMonthNameYear = new(
        $@"(?<!\d)(?<d>\d{{1,2}})[ ./\-]?(?<m>{MonthNames})(?![A-Z])[ ./\-,]?(?<y>\d{{4}}|\d{{2}})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex MonthNameDayYear = new(
        $@"(?<![A-Z])(?<m>{MonthNames})(?![A-Z])[ .]?(?<d>\d{{1,2}})(?:ST|ND|RD|TH)?,?[ ,]+(?<y>\d{{4}})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex MonthNameYear = new(
        $@"(?<![A-Z])(?<m>{MonthNames})(?![A-Z])[ ./\-]?(?<y>\d{{4}}|\d{{2}})(?!\d)", RegexOptions.Compiled);
    private static readonly Regex YearMonth = new(@"(?<![\d./\-])(?<y>20\d{2})[./\-](?<m>\d{1,2})(?![\d./\-])", RegexOptions.Compiled);
    private static readonly Regex MonthYear4 = new(@"(?<![\d./\-])(?<m>\d{1,2})[./\-](?<y>20\d{2})(?![\d./\-])", RegexOptions.Compiled);
    // Patterns below are too easily confused with lot numbers or fractions: accepted only next to a keyword.
    private static readonly Regex MonthYear2 = new(@"(?<![\d./\-])(?<m>\d{1,2})[./\-](?<y>\d{2})(?![\d./\-])", RegexOptions.Compiled);
    private static readonly Regex Compact6 = new(@"(?<!\d)(?<d>\d{6})(?!\d)", RegexOptions.Compiled);

    private const int LabelWindow = 30;
    private const int LabelAfterWindow = 25;

    /// <summary>
    /// A label printed after its date, e.g. a sticker with "071127" above "GUNA SEBELUM". Used only when no label
    /// comes before the date, and only when the label is not followed by a date of its own.
    /// </summary>
    private static DateLabel LabelAfter(RawDate r, List<Keyword> keywords, List<RawDate> raw)
    {
        var end = r.Index + r.Length;
        var next = keywords.Where(k => k.Start >= end && k.Start - end <= LabelAfterWindow).OrderBy(k => k.Start).FirstOrDefault();
        if (next is null) return DateLabel.None;
        var dateBetween = raw.Any(d => d.Index >= end && d.Index < next.Start);
        var ownDate = raw.Any(d => d.Index >= next.End && d.Index - next.End <= LabelAfterWindow);
        return dateBetween || ownDate ? DateLabel.None : next.Label;
    }

    public static ParsedExpiry Parse(string? text, ParseOptions options)
    {
        var notes = new List<string>();
        if (string.IsNullOrWhiteSpace(text))
            return new ParsedExpiry(null, null, null, null, 0, false, [], ["No text to read."]);

        var s = Normalize(text);
        var order = options.Order;
        var orderKnown = options.OrderKnown;
        if (HintDmy.IsMatch(s)) { order = DateOrder.DMY; orderKnown = true; notes.Add("Printed format hint DD/MM used."); }
        else if (HintMdy.IsMatch(s)) { order = DateOrder.MDY; orderKnown = true; notes.Add("Printed format hint MM/DD used."); }
        else if (HintYmd.IsMatch(s)) { order = DateOrder.YMD; orderKnown = true; notes.Add("Printed format hint YY/MM/DD used."); }

        var keywords = FindKeywords(s);
        var raw = FindDates(s, order, options.Today);
        var headerLabels = HeaderLabels(s, keywords, raw);
        if (headerLabels.Count > 0) notes.Add("Labels printed as column headings were matched to the dates below them in order.");

        // Assign each date the closest keyword before it, without crossing another date.
        var candidates = new List<DateCandidate>();
        var previousEnd = 0;
        foreach (var r in raw.OrderBy(r => r.Index))
        {
            var windowStart = Math.Max(previousEnd, r.Index - LabelWindow);
            var label = headerLabels.TryGetValue(r.Index, out var heading)
                ? heading
                : keywords
                    .Where(k => k.End <= r.Index && k.End >= windowStart && k.Start >= windowStart)
                    .OrderByDescending(k => k.End)
                    .Select(k => k.Label)
                    .FirstOrDefault(DateLabel.None);
            if (label == DateLabel.None) label = LabelAfter(r, keywords, raw);
            previousEnd = r.Index + r.Length;
            if (r.NeedsLabel && label == DateLabel.None) continue;
            candidates.Add(new DateCandidate(r.Date, label, r.Precision, r.Text, r.Ambiguous && !orderKnown, r.Index));
        }

        return Choose(candidates, options, orderKnown, notes);
    }

    private static ParsedExpiry Choose(List<DateCandidate> candidates, ParseOptions options, bool orderKnown, List<string> notes)
    {
        candidates = CheckLabels(candidates, options.Today, notes);
        var expiry = candidates.Where(c => c.Label == DateLabel.Expiry).ToList();
        var manufacture = candidates.Where(c => c.Label == DateLabel.Manufacture).ToList();
        var unlabeled = candidates.Where(c => c.Label == DateLabel.None).ToList();

        DateCandidate? chosen = null;
        DateCandidate? mfgCandidate = manufacture.FirstOrDefault();
        DateOnly? mfgDate = mfgCandidate?.AsManufactureDate;
        double confidence = 0;
        ExpiryOrigin? origin = null;

        if (expiry.Count > 0)
        {
            chosen = expiry[0];
            origin = ExpiryOrigin.Printed;
            confidence = chosen.Precision == DatePrecision.Day ? 0.95 : 0.9;
            if (expiry.Select(e => e.Date).Distinct().Count() > 1)
            {
                confidence -= 0.25;
                notes.Add("Several different expiry dates are printed; the first one was used.");
            }
        }
        else if (unlabeled.Count > 0)
        {
            var distinct = unlabeled.Select(c => c.Date).Distinct().OrderBy(d => d).ToList();
            var latest = unlabeled.OrderByDescending(c => c.Date).First();
            origin = ExpiryOrigin.Inferred;

            if (mfgDate is not null)
            {
                chosen = unlabeled.Where(c => c.Date > mfgDate).OrderByDescending(c => c.Date).FirstOrDefault();
                confidence = 0.8;
                if (chosen is not null) notes.Add("Unlabeled date after the manufacture date was taken as the expiry date.");
            }
            else if (distinct.Count == 2)
            {
                chosen = latest;
                mfgCandidate = unlabeled.OrderBy(c => c.Date).First();
                mfgDate = mfgCandidate.AsManufactureDate;
                confidence = 0.8;
                notes.Add("Two unlabeled dates: the later was taken as expiry and the earlier as manufacture.");
            }
            else if (distinct.Count == 1)
            {
                if (latest.Date > options.Today)
                {
                    chosen = latest;
                    confidence = 0.65;
                    notes.Add("A single unlabeled date was taken as the expiry date.");
                }
                else
                {
                    mfgCandidate = latest;
                    mfgDate = latest.AsManufactureDate;
                    notes.Add("A single unlabeled date is not in the future; it was treated as the manufacture date.");
                }
            }
            else
            {
                chosen = latest;
                confidence = 0.5;
                notes.Add("Several unlabeled dates: the latest was taken as the expiry date.");
            }
        }

        DateOnly? expiryDate = chosen?.Date;
        DatePrecision? precision = chosen?.Precision;
        var ambiguous = chosen?.AmbiguousOrder ?? false;

        if (chosen is null && mfgDate is not null)
        {
            if (options.ShelfLifeDays is > 0)
            {
                expiryDate = mfgDate.Value.AddDays(options.ShelfLifeDays.Value);
                precision = DatePrecision.Day;
                origin = ExpiryOrigin.DerivedFromManufacture;
                // A labeled MFG date plus master-data shelf life is reliable; a guessed manufacture date is not.
                confidence = mfgCandidate?.Label == DateLabel.Manufacture ? 0.8 : 0.6;
                ambiguous = mfgCandidate?.AmbiguousOrder ?? false;
                notes.Add($"No expiry date printed; derived as manufacture date + {options.ShelfLifeDays} days of shelf life.");
            }
            else
            {
                origin = null;
                notes.Add("Only a manufacture date was found and the item's shelf life is unknown.");
            }
        }

        if (expiryDate is null)
        {
            if (candidates.Count == 0) notes.Add("No date was found in the text.");
            return new ParsedExpiry(null, null, null, mfgDate, 0, false, candidates, notes);
        }

        if (precision == DatePrecision.Month)
            notes.Add("Only month and year are printed; the last day of the month is used.");

        if (ambiguous && !orderKnown)
        {
            confidence -= 0.2;
            notes.Add("Day and month could be swapped (e.g. 03/04): the supplier's date format is not configured.");
        }

        return new ParsedExpiry(expiryDate, precision, origin, mfgDate,
            Math.Round(Math.Clamp(confidence, 0.05, 1), 2), ambiguous, candidates, notes);
    }

    /// <summary>
    /// Fixes labels that cannot be right: an expiry before the manufacture date means the two were swapped,
    /// and a manufacture date in the future is not a manufacture date.
    /// </summary>
    private static List<DateCandidate> CheckLabels(List<DateCandidate> candidates, DateOnly today, List<string> notes)
    {
        var expiry = candidates.FirstOrDefault(c => c.Label == DateLabel.Expiry);
        var manufacture = candidates.FirstOrDefault(c => c.Label == DateLabel.Manufacture);
        if (expiry is not null && manufacture is not null && expiry.Date < manufacture.AsManufactureDate)
        {
            notes.Add("The expiry date was earlier than the manufacture date: the two labels were swapped.");
            candidates = candidates.Select(c =>
                c == expiry ? c with { Label = DateLabel.Manufacture } :
                c == manufacture ? c with { Label = DateLabel.Expiry } : c).ToList();
        }

        var latestPossibleManufacture = today.AddDays(2); // allow for time zones and printing ahead
        if (candidates.Any(c => c.Label == DateLabel.Manufacture && c.AsManufactureDate > latestPossibleManufacture))
        {
            notes.Add("A date labeled as manufacture is in the future, so it was not treated as a manufacture date.");
            candidates = candidates.Select(c =>
                c.Label == DateLabel.Manufacture && c.AsManufactureDate > latestPossibleManufacture
                    ? c with { Label = DateLabel.None } : c).ToList();
        }
        return candidates;
    }

    /// <summary>
    /// Labels printed as column headings, e.g. "BEST BEFORE / PRODUCTION DATE" with "15/08/2027 16/08/2026" on the
    /// next line: the n-th label belongs to the n-th date. Returns the label for each such date, by its position.
    /// </summary>
    private static Dictionary<int, DateLabel> HeaderLabels(string s, List<Keyword> keywords, List<RawDate> raw)
    {
        var result = new Dictionary<int, DateLabel>();
        var lines = new List<(int Start, int End)>();
        var start = 0;
        for (var i = 0; i <= s.Length; i++)
        {
            if (i == s.Length || s[i] == '\n')
            {
                lines.Add((start, i));
                start = i + 1;
            }
        }

        for (var i = 0; i < lines.Count; i++)
        {
            var (ls, le) = lines[i];
            var headings = keywords.Where(k => k.Start >= ls && k.End <= le).OrderBy(k => k.Start).ToList();
            if (headings.Count < 2 || raw.Any(r => r.Index >= ls && r.Index < le)) continue;

            // The dates may come a line or two lower, e.g. under a "LOT ..." line.
            for (var j = i + 1; j < lines.Count && j <= i + 3; j++)
            {
                var (ns, ne) = lines[j];
                if (string.IsNullOrWhiteSpace(s[ns..ne])) continue;
                if (keywords.Any(k => k.Start >= ns && k.End <= ne)) break; // the dates have their own labels
                var dates = raw.Where(r => r.Index >= ns && r.Index < ne).OrderBy(r => r.Index).ToList();
                if (dates.Count == 0) continue;
                if (dates.Count < 2) break;
                for (var k = 0; k < Math.Min(headings.Count, dates.Count); k++) result[dates[k].Index] = headings[k].Label;
                break;
            }
        }
        return result;
    }

    private sealed record RawDate(DateOnly Date, DatePrecision Precision, string Text, bool Ambiguous, int Index, int Length, bool NeedsLabel);

    private sealed record Keyword(DateLabel Label, int Start, int End);

    private static List<Keyword> FindKeywords(string s)
    {
        var list = new List<Keyword>();
        foreach (Match m in ExpiryKeyword.Matches(s)) list.Add(new Keyword(DateLabel.Expiry, m.Index, m.Index + m.Length));
        foreach (Match m in ManufactureKeyword.Matches(s)) list.Add(new Keyword(DateLabel.Manufacture, m.Index, m.Index + m.Length));
        return list;
    }

    private static List<RawDate> FindDates(string s, DateOrder order, DateOnly today)
    {
        var used = new bool[s.Length];
        var found = new List<RawDate>();

        void Scan(Regex regex, Func<Match, (DateOnly Date, DatePrecision Precision, bool Ambiguous)?> convert, bool needsLabel = false)
        {
            foreach (Match m in regex.Matches(s))
            {
                if (Enumerable.Range(m.Index, m.Length).Any(i => used[i])) continue;
                var result = convert(m);
                if (result is null) continue;
                var (date, precision, ambiguous) = result.Value;
                if (Math.Abs(date.Year - today.Year) > 15) continue;
                for (var i = m.Index; i < m.Index + m.Length; i++) used[i] = true;
                found.Add(new RawDate(date, precision, m.Value, ambiguous, m.Index, m.Length, needsLabel));
            }
        }

        Scan(Ymd, m => Day(Int(m, "y"), Int(m, "a"), Int(m, "b")));
        Scan(DayMonthNameYear, m => Day(Year(m.Groups["y"].Value), MonthNumbers[m.Groups["m"].Value], Int(m, "d")));
        Scan(MonthNameDayYear, m => Day(Int(m, "y"), MonthNumbers[m.Groups["m"].Value], Int(m, "d")));
        Scan(Numeric3, m => FromNumeric3(m, order));
        Scan(Compact8, m => FromCompact8(m.Groups["d"].Value, order));
        Scan(MonthNameYear, m => Month(Year(m.Groups["y"].Value), MonthNumbers[m.Groups["m"].Value]));
        Scan(YearMonth, m => Month(Int(m, "y"), Int(m, "m")));
        Scan(MonthYear4, m => Month(Int(m, "y"), Int(m, "m")));
        Scan(MonthYear2, m => Month(Year(m.Groups["y"].Value), Int(m, "m")), needsLabel: true);
        Scan(Compact6, m => FromCompact6(m.Groups["d"].Value, order), needsLabel: true);
        return found;
    }

    private static (DateOnly, DatePrecision, bool)? FromNumeric3(Match m, DateOrder order)
    {
        var a = Int(m, "a");
        var b = Int(m, "b");
        var c = m.Groups["c"].Value;

        if (order == DateOrder.YMD && c.Length == 2)
            return Day(Year(m.Groups["a"].Value), b, int.Parse(c));

        var year = Year(c);
        var ambiguous = a <= 12 && b <= 12 && a != b;
        var (day, month) = order == DateOrder.MDY ? (b, a) : (a, b);
        var date = Day(year, month, day);
        if (date is null && !ambiguous)
            date = Day(year, day, month); // e.g. 25/12 under MDY can only be day-first
        return date is null ? null : (date.Value.Item1, DatePrecision.Day, ambiguous);
    }

    private static (DateOnly, DatePrecision, bool)? FromCompact8(string d, DateOrder order)
    {
        if (d.StartsWith("20") && Day(int.Parse(d[..4]), int.Parse(d[4..6]), int.Parse(d[6..])) is { } ymd)
            return ymd;
        var a = int.Parse(d[..2]);
        var b = int.Parse(d[2..4]);
        var year = int.Parse(d[4..]);
        var ambiguous = a <= 12 && b <= 12 && a != b;
        var date = order == DateOrder.MDY ? Day(year, a, b) : Day(year, b, a);
        return date is null ? null : (date.Value.Item1, DatePrecision.Day, ambiguous);
    }

    private static (DateOnly, DatePrecision, bool)? FromCompact6(string d, DateOrder order)
    {
        var p1 = int.Parse(d[..2]);
        var p2 = int.Parse(d[2..4]);
        var p3 = int.Parse(d[4..]);
        if (order == DateOrder.YMD) return Day(2000 + p1, p2, p3);
        var ambiguous = p1 <= 12 && p2 <= 12 && p1 != p2;
        var date = order == DateOrder.MDY ? Day(2000 + p3, p1, p2) : Day(2000 + p3, p2, p1);
        return date is null ? null : (date.Value.Item1, DatePrecision.Day, ambiguous);
    }

    private static (DateOnly, DatePrecision, bool)? Day(int year, int month, int day)
    {
        if (month is < 1 or > 12 || day < 1 || year is < 2000 or > 2099) return null;
        if (day > DateTime.DaysInMonth(year, month)) return null;
        return (new DateOnly(year, month, day), DatePrecision.Day, false);
    }

    private static (DateOnly, DatePrecision, bool)? Month(int year, int month)
    {
        if (month is < 1 or > 12 || year is < 2000 or > 2099) return null;
        return (new DateOnly(year, month, DateTime.DaysInMonth(year, month)), DatePrecision.Month, false);
    }

    private static int Int(Match m, string group) => int.Parse(m.Groups[group].Value);

    private static int Year(string y) => y.Length == 2 ? 2000 + int.Parse(y) : int.Parse(y);

    /// <summary>Upper-cases, tidies separators and fixes common OCR confusions inside numbers (O→0, I/L/|→1).</summary>
    internal static string Normalize(string text)
    {
        var s = text.ToUpperInvariant().Replace('\r', '\n').Replace('\\', '/');
        s = Regex.Replace(s, @"[ \t]*([./\-])[ \t]*", "$1");
        s = Regex.Replace(s, @"[ \t]+", " ");
        // OCR sometimes runs two dates together: "15/08/202716/08/2026" -> "15/08/2027 16/08/2026".
        s = Regex.Replace(s, @"(\d{1,2}[./\-]\d{1,2}[./\-]20\d{2})(?=\d{1,2}[./\-]\d{1,2}[./\-]\d{2})", "$1 ");
        // ...or reads the slash between two compact dates as a 1 or 7: "04082027105082026A" -> "04082027/05082026A".
        s = Regex.Replace(s, @"(?<!\d)([0-3]\d[01]\d20\d{2})[17]([0-3]\d[01]\d20\d{2})(?!\d)", "$1/$2");

        var chars = s.ToCharArray();
        // Digits in the word (run of non-spaces) around each position: "O4O82O27/O5O82O26A" is mostly digits.
        var digitsInWord = new int[chars.Length];
        for (var i = 0; i < chars.Length;)
        {
            if (char.IsWhiteSpace(chars[i])) { i++; continue; }
            var j = i;
            while (j < chars.Length && !char.IsWhiteSpace(chars[j])) j++;
            var digits = 0;
            for (var k = i; k < j; k++) if (char.IsAsciiDigit(chars[k])) digits++;
            for (var k = i; k < j; k++) digitsInWord[k] = digits;
            i = j;
        }

        static bool DigitOrSep(char x) => char.IsAsciiDigit(x) || x is '/' or '.' or '-';
        static bool OtherLetter(char x) => char.IsAsciiLetter(x) && x is not ('O' or 'I' or 'L');
        for (var pass = 0; pass < 2; pass++)
        {
            for (var i = 0; i < chars.Length; i++)
            {
                var c = chars[i];
                if (c is not ('O' or 'I' or 'L' or '|')) continue;
                var prev = i > 0 ? chars[i - 1] : ' ';
                var next = i < chars.Length - 1 ? chars[i + 1] : ' ';
                // Between digits ("1O/O6") or, inside a word that is mostly a number, next to a digit at its edge
                // ("O4O82O27"). Never next to another letter, so "LOT", "OIL" and "1L" stay as they are.
                var between = DigitOrSep(prev) && DigitOrSep(next) && (char.IsAsciiDigit(prev) || char.IsAsciiDigit(next));
                var edgeOfNumber = digitsInWord[i] >= 4 && (char.IsAsciiDigit(prev) || char.IsAsciiDigit(next))
                                   && !OtherLetter(prev) && !OtherLetter(next);
                if (between || edgeOfNumber) chars[i] = c == 'O' ? '0' : '1';
            }
        }
        return new string(chars);
    }
}

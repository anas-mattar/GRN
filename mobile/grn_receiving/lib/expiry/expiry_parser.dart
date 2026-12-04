// Port of src/Grn.Gateway/Extraction/ExpiryParser.cs. Keep both files in step: the phone reads offline with
// these rules and the server checks the same photo with the C# version.

enum DateOrder { dmy, mdy, ymd }

enum DateLabel { none, expiry, manufacture }

enum DatePrecision { day, month }

enum ExpiryOrigin { printed, inferred, derivedFromManufacture }

DateOrder dateOrderFromApi(String? s) => switch (s?.toUpperCase()) {
      'MDY' => DateOrder.mdy,
      'YMD' => DateOrder.ymd,
      _ => DateOrder.dmy,
    };

/// A calendar date without time, compared by value.
class Ymd implements Comparable<Ymd> {
  const Ymd(this.year, this.month, this.day);

  final int year;
  final int month;
  final int day;

  factory Ymd.fromDateTime(DateTime d) => Ymd(d.year, d.month, d.day);

  static Ymd? tryParse(String? s) {
    if (s == null) return null;
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
    if (m == null) return null;
    return _valid(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  }

  DateTime toDateTime() => DateTime.utc(year, month, day);

  Ymd addDays(int days) => Ymd.fromDateTime(toDateTime().add(Duration(days: days)));

  int get dayNumber => toDateTime().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

  @override
  int compareTo(Ymd other) => dayNumber.compareTo(other.dayNumber);

  bool operator <(Ymd o) => compareTo(o) < 0;
  bool operator >(Ymd o) => compareTo(o) > 0;

  @override
  bool operator ==(Object other) => other is Ymd && other.year == year && other.month == month && other.day == day;

  @override
  int get hashCode => Object.hash(year, month, day);

  /// yyyy-MM-dd, the format used by the API.
  @override
  String toString() =>
      '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
}

class DateCandidate {
  const DateCandidate(this.date, this.label, this.precision, this.text, this.ambiguousOrder, this.index);

  DateCandidate withLabel(DateLabel label) => DateCandidate(date, label, precision, text, ambiguousOrder, index);

  /// For month-only dates, the last day of the month.
  final Ymd date;
  final DateLabel label;
  final DatePrecision precision;
  final String text;
  final bool ambiguousOrder;
  final int index;

  /// Month-only manufacture dates count from the first day of the month.
  Ymd get asManufactureDate => precision == DatePrecision.month ? Ymd(date.year, date.month, 1) : date;
}

class ParseOptions {
  const ParseOptions({required this.today, this.order = DateOrder.dmy, this.orderKnown = false, this.shelfLifeDays});

  final DateOrder order;

  /// True when [order] comes from the supplier's template rather than a default guess.
  final bool orderKnown;
  final int? shelfLifeDays;
  final Ymd today;
}

class ParsedExpiry {
  const ParsedExpiry({
    this.expiryDate,
    this.precision,
    this.origin,
    this.manufactureDate,
    this.confidence = 0,
    this.ambiguousOrder = false,
    this.candidates = const [],
    this.notes = const [],
  });

  final Ymd? expiryDate;
  final DatePrecision? precision;
  final ExpiryOrigin? origin;
  final Ymd? manufactureDate;
  final double confidence;
  final bool ambiguousOrder;
  final List<DateCandidate> candidates;
  final List<String> notes;
}

class _RawDate {
  _RawDate(this.date, this.precision, this.text, this.ambiguous, this.index, this.length, this.needsLabel);
  final Ymd date;
  final DatePrecision precision;
  final String text;
  final bool ambiguous;
  final int index;
  final int length;
  final bool needsLabel;
}

class _Keyword {
  _Keyword(this.label, this.start, this.end);
  final DateLabel label;
  final int start;
  final int end;
}

typedef _Conv = (Ymd, DatePrecision, bool);

Ymd? _valid(int year, int month, int day) {
  if (month < 1 || month > 12 || day < 1 || year < 2000 || year > 2099) return null;
  if (day > _daysInMonth(year, month)) return null;
  return Ymd(year, month, day);
}

int _daysInMonth(int year, int month) => DateTime.utc(year, month + 1, 0).day;

class ExpiryParser {
  static const _monthNames =
      'JANUARY|JANUARI|JAN|FEBRUARY|FEBRUARI|FEB|MARCH|MAC|MAR|APRIL|APR|MAY|MEI|JUNE|JUN|JULY|JULAI|JUL|'
      'AUGUST|OGOS|OGO|AUG|SEPTEMBER|SEPT|SEP|OCTOBER|OKTOBER|OCT|OKT|NOVEMBER|NOV|DECEMBER|DISEMBER|DEC|DIS';

  static const _monthNumbers = {
    'JAN': 1, 'JANUARY': 1, 'JANUARI': 1,
    'FEB': 2, 'FEBRUARY': 2, 'FEBRUARI': 2,
    'MAR': 3, 'MARCH': 3, 'MAC': 3,
    'APR': 4, 'APRIL': 4,
    'MAY': 5, 'MEI': 5,
    'JUN': 6, 'JUNE': 6,
    'JUL': 7, 'JULY': 7, 'JULAI': 7,
    'AUG': 8, 'AUGUST': 8, 'OGO': 8, 'OGOS': 8,
    'SEP': 9, 'SEPT': 9, 'SEPTEMBER': 9,
    'OCT': 10, 'OCTOBER': 10, 'OKT': 10, 'OKTOBER': 10,
    'NOV': 11, 'NOVEMBER': 11,
    'DEC': 12, 'DECEMBER': 12, 'DIS': 12, 'DISEMBER': 12,
  };

  static final _expiryKeyword = RegExp(
      r'(?<![A-Z])(?:EXP(?:IRY|IRES|IRATION|IRE)?(?:\s*DATE)?|E\.X\.P|BEST\s*BEFORE(?:\s*END)?|BEST\s*BY|BBE|B\.B|BB|'
      r'USE\s*BY|USE\s*BEFORE|ED|TARIKH\s*LUPUT|LUPUT|GUNA\s*SEBELUM)(?![A-Z])'
      r'|انتهاء|الانتهاء|ينتهي|صالح\s*(?:حتى|لغاية)|الصلاحية');

  static final _manufactureKeyword = RegExp(
      r'(?<![A-Z])(?:MFG(?:\s*DATE)?|MFD|MANUFACTURED(?:\s*ON)?|MANUFACTURE(?:\s*DATE)?|MANUF|PROD(?:UCTION|UCED)?(?:\s*DATE)?|'
      r'PRD|PD|PKD|PACKED(?:\s*ON)?|PACKING\s*DATE|MF|DOM|TARIKH\s*(?:DIBUAT|PENGELUARAN|KILANG|BUAT)|DIBUAT)(?![A-Z])'
      r'|إنتاج|انتاج|الإنتاج|الانتاج|تاريخ\s*الصنع');

  static final _hintDmy = RegExp(r'(?<![A-Z])DD[./\-]?MM[./\-]?(?:YY){1,2}(?![A-Z])');
  static final _hintMdy = RegExp(r'(?<![A-Z])MM[./\-]?DD[./\-]?(?:YY){1,2}(?![A-Z])');
  static final _hintYmd = RegExp(r'(?<![A-Z])(?:YY){1,2}[./\-]?MM[./\-]?DD(?![A-Z])');

  static final _ymd = RegExp(r'(?<!\d)(?<y>20\d{2})(?<s>[./\- ])(?<a>\d{1,2})\k<s>(?<b>\d{1,2})(?!\d)');
  static final _numeric3 = RegExp(r'(?<!\d)(?<a>\d{1,2})(?<s>[./\- ])(?<b>\d{1,2})\k<s>(?<c>\d{4}|\d{2})(?!\d)');
  static final _compact8 = RegExp(r'(?<!\d)(?<d>\d{8})(?!\d)');
  static final _dayMonthNameYear =
      RegExp('(?<!\\d)(?<d>\\d{1,2})[ ./\\-]?(?<m>$_monthNames)(?![A-Z])[ ./\\-,]?(?<y>\\d{4}|\\d{2})(?!\\d)');
  static final _monthNameDayYear =
      RegExp('(?<![A-Z])(?<m>$_monthNames)(?![A-Z])[ .]?(?<d>\\d{1,2})(?:ST|ND|RD|TH)?,?[ ,]+(?<y>\\d{4})(?!\\d)');
  static final _monthNameYear = RegExp('(?<![A-Z])(?<m>$_monthNames)(?![A-Z])[ ./\\-]?(?<y>\\d{4}|\\d{2})(?!\\d)');
  static final _yearMonth = RegExp(r'(?<![\d./\-])(?<y>20\d{2})[./\-](?<m>\d{1,2})(?![\d./\-])');
  static final _monthYear4 = RegExp(r'(?<![\d./\-])(?<m>\d{1,2})[./\-](?<y>20\d{2})(?![\d./\-])');
  // Too easily confused with lot numbers or fractions: accepted only next to a keyword.
  static final _monthYear2 = RegExp(r'(?<![\d./\-])(?<m>\d{1,2})[./\-](?<y>\d{2})(?![\d./\-])');
  static final _compact6 = RegExp(r'(?<!\d)(?<d>\d{6})(?!\d)');

  static const _labelWindow = 30;
  static const _labelAfterWindow = 25;

  /// A label printed after its date, e.g. a sticker with "071127" above "GUNA SEBELUM". Used only when no label
  /// comes before the date, and only when the label is not followed by a date of its own.
  static DateLabel _labelAfter(_RawDate r, List<_Keyword> keywords, List<_RawDate> raw) {
    final end = r.index + r.length;
    final after = keywords.where((k) => k.start >= end && k.start - end <= _labelAfterWindow).toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    if (after.isEmpty) return DateLabel.none;
    final next = after.first;
    final dateBetween = raw.any((d) => d.index >= end && d.index < next.start);
    final ownDate = raw.any((d) => d.index >= next.end && d.index - next.end <= _labelAfterWindow);
    return dateBetween || ownDate ? DateLabel.none : next.label;
  }

  static ParsedExpiry parse(String? text, ParseOptions options) {
    final notes = <String>[];
    if (text == null || text.trim().isEmpty) return const ParsedExpiry(notes: ['No text to read.']);

    final s = normalize(text);
    var order = options.order;
    var orderKnown = options.orderKnown;
    if (_hintDmy.hasMatch(s)) {
      order = DateOrder.dmy;
      orderKnown = true;
      notes.add('Printed format hint DD/MM used.');
    } else if (_hintMdy.hasMatch(s)) {
      order = DateOrder.mdy;
      orderKnown = true;
      notes.add('Printed format hint MM/DD used.');
    } else if (_hintYmd.hasMatch(s)) {
      order = DateOrder.ymd;
      orderKnown = true;
      notes.add('Printed format hint YY/MM/DD used.');
    }

    final keywords = _findKeywords(s);
    final raw = _findDates(s, order, options.today)..sort((a, b) => a.index.compareTo(b.index));
    final headerLabels = _headerLabels(s, keywords, raw);
    if (headerLabels.isNotEmpty) notes.add('Labels printed as column headings were matched to the dates below them in order.');

    final candidates = <DateCandidate>[];
    var previousEnd = 0;
    for (final r in raw) {
      final windowStart = previousEnd > r.index - _labelWindow ? previousEnd : r.index - _labelWindow;
      final inWindow = keywords.where((k) => k.end <= r.index && k.end >= windowStart && k.start >= windowStart).toList()
        ..sort((a, b) => b.end.compareTo(a.end));
      var label = headerLabels[r.index] ?? (inWindow.isEmpty ? DateLabel.none : inWindow.first.label);
      if (label == DateLabel.none) label = _labelAfter(r, keywords, raw);
      previousEnd = r.index + r.length;
      if (r.needsLabel && label == DateLabel.none) continue;
      candidates.add(DateCandidate(r.date, label, r.precision, r.text, r.ambiguous && !orderKnown, r.index));
    }

    return _choose(candidates, options, orderKnown, notes);
  }

  static ParsedExpiry _choose(List<DateCandidate> candidates, ParseOptions options, bool orderKnown, List<String> notes) {
    candidates = _checkLabels(candidates, options.today, notes);
    final expiry = candidates.where((c) => c.label == DateLabel.expiry).toList();
    final manufacture = candidates.where((c) => c.label == DateLabel.manufacture).toList();
    final unlabeled = candidates.where((c) => c.label == DateLabel.none).toList();

    DateCandidate? chosen;
    DateCandidate? mfgCandidate = manufacture.isEmpty ? null : manufacture.first;
    Ymd? mfgDate = mfgCandidate?.asManufactureDate;
    double confidence = 0;
    ExpiryOrigin? origin;

    if (expiry.isNotEmpty) {
      chosen = expiry.first;
      origin = ExpiryOrigin.printed;
      confidence = chosen.precision == DatePrecision.day ? 0.95 : 0.9;
      if (expiry.map((e) => e.date).toSet().length > 1) {
        confidence -= 0.25;
        notes.add('Several different expiry dates are printed; the first one was used.');
      }
    } else if (unlabeled.isNotEmpty) {
      final distinct = unlabeled.map((c) => c.date).toSet().toList()..sort();
      final byDateDesc = [...unlabeled]..sort((a, b) => b.date.compareTo(a.date));
      final latest = byDateDesc.first;
      origin = ExpiryOrigin.inferred;

      if (mfgDate != null) {
        final after = byDateDesc.where((c) => c.date > mfgDate!).toList();
        chosen = after.isEmpty ? null : after.first;
        confidence = 0.8;
        if (chosen != null) notes.add('Unlabeled date after the manufacture date was taken as the expiry date.');
      } else if (distinct.length == 2) {
        chosen = latest;
        mfgCandidate = byDateDesc.last;
        mfgDate = mfgCandidate.asManufactureDate;
        confidence = 0.8;
        notes.add('Two unlabeled dates: the later was taken as expiry and the earlier as manufacture.');
      } else if (distinct.length == 1) {
        if (latest.date > options.today) {
          chosen = latest;
          confidence = 0.65;
          notes.add('A single unlabeled date was taken as the expiry date.');
        } else {
          mfgCandidate = latest;
          mfgDate = latest.asManufactureDate;
          notes.add('A single unlabeled date is not in the future; it was treated as the manufacture date.');
        }
      } else {
        chosen = latest;
        confidence = 0.5;
        notes.add('Several unlabeled dates: the latest was taken as the expiry date.');
      }
    }

    Ymd? expiryDate = chosen?.date;
    DatePrecision? precision = chosen?.precision;
    var ambiguous = chosen?.ambiguousOrder ?? false;

    if (chosen == null && mfgDate != null) {
      final shelfLife = options.shelfLifeDays;
      if (shelfLife != null && shelfLife > 0) {
        expiryDate = mfgDate.addDays(shelfLife);
        precision = DatePrecision.day;
        origin = ExpiryOrigin.derivedFromManufacture;
        // A labeled MFG date plus master-data shelf life is reliable; a guessed manufacture date is not.
        confidence = mfgCandidate?.label == DateLabel.manufacture ? 0.8 : 0.6;
        ambiguous = mfgCandidate?.ambiguousOrder ?? false;
        notes.add('No expiry date printed; derived as manufacture date + $shelfLife days of shelf life.');
      } else {
        origin = null;
        notes.add("Only a manufacture date was found and the item's shelf life is unknown.");
      }
    }

    if (expiryDate == null) {
      if (candidates.isEmpty) notes.add('No date was found in the text.');
      return ParsedExpiry(manufactureDate: mfgDate, candidates: candidates, notes: notes);
    }

    if (precision == DatePrecision.month) notes.add('Only month and year are printed; the last day of the month is used.');

    if (ambiguous && !orderKnown) {
      confidence -= 0.2;
      notes.add("Day and month could be swapped (e.g. 03/04): the supplier's date format is not configured.");
    }

    return ParsedExpiry(
      expiryDate: expiryDate,
      precision: precision,
      origin: origin,
      manufactureDate: mfgDate,
      confidence: (confidence.clamp(0.05, 1.0) * 100).round() / 100,
      ambiguousOrder: ambiguous,
      candidates: candidates,
      notes: notes,
    );
  }

  /// Fixes labels that cannot be right: an expiry before the manufacture date means the two were swapped,
  /// and a manufacture date in the future is not a manufacture date.
  static List<DateCandidate> _checkLabels(List<DateCandidate> candidates, Ymd today, List<String> notes) {
    final expiry = candidates.where((c) => c.label == DateLabel.expiry).firstOrNull;
    final manufacture = candidates.where((c) => c.label == DateLabel.manufacture).firstOrNull;
    if (expiry != null && manufacture != null && expiry.date < manufacture.asManufactureDate) {
      notes.add('The expiry date was earlier than the manufacture date: the two labels were swapped.');
      candidates = [
        for (final c in candidates)
          identical(c, expiry)
              ? c.withLabel(DateLabel.manufacture)
              : identical(c, manufacture)
                  ? c.withLabel(DateLabel.expiry)
                  : c
      ];
    }

    final latestPossibleManufacture = today.addDays(2); // allow for time zones and printing ahead
    if (candidates.any((c) => c.label == DateLabel.manufacture && c.asManufactureDate > latestPossibleManufacture)) {
      notes.add('A date labeled as manufacture is in the future, so it was not treated as a manufacture date.');
      candidates = [
        for (final c in candidates)
          c.label == DateLabel.manufacture && c.asManufactureDate > latestPossibleManufacture ? c.withLabel(DateLabel.none) : c
      ];
    }
    return candidates;
  }

  /// Labels printed as column headings, e.g. "BEST BEFORE / PRODUCTION DATE" with "15/08/2027 16/08/2026" on the
  /// next line: the n-th label belongs to the n-th date. Returns the label for each such date, by its position.
  static Map<int, DateLabel> _headerLabels(String s, List<_Keyword> keywords, List<_RawDate> raw) {
    final result = <int, DateLabel>{};
    final lines = <(int, int)>[];
    var start = 0;
    for (var i = 0; i <= s.length; i++) {
      if (i == s.length || s[i] == '\n') {
        lines.add((start, i));
        start = i + 1;
      }
    }

    for (var i = 0; i < lines.length; i++) {
      final (ls, le) = lines[i];
      final headings = keywords.where((k) => k.start >= ls && k.end <= le).toList()
        ..sort((a, b) => a.start.compareTo(b.start));
      if (headings.length < 2 || raw.any((r) => r.index >= ls && r.index < le)) continue;

      // The dates may come a line or two lower, e.g. under a "LOT ..." line.
      for (var j = i + 1; j < lines.length && j <= i + 3; j++) {
        final (ns, ne) = lines[j];
        if (s.substring(ns, ne).trim().isEmpty) continue;
        if (keywords.any((k) => k.start >= ns && k.end <= ne)) break; // the dates have their own labels
        final dates = raw.where((r) => r.index >= ns && r.index < ne).toList()
          ..sort((a, b) => a.index.compareTo(b.index));
        if (dates.isEmpty) continue;
        if (dates.length < 2) break;
        for (var k = 0; k < headings.length && k < dates.length; k++) {
          result[dates[k].index] = headings[k].label;
        }
        break;
      }
    }
    return result;
  }

  static List<_Keyword> _findKeywords(String s) => [
        for (final m in _expiryKeyword.allMatches(s)) _Keyword(DateLabel.expiry, m.start, m.end),
        for (final m in _manufactureKeyword.allMatches(s)) _Keyword(DateLabel.manufacture, m.start, m.end),
      ];

  static List<_RawDate> _findDates(String s, DateOrder order, Ymd today) {
    final used = List<bool>.filled(s.length, false);
    final found = <_RawDate>[];

    void scan(RegExp regex, _Conv? Function(RegExpMatch m) convert, {bool needsLabel = false}) {
      for (final m in regex.allMatches(s)) {
        var overlaps = false;
        for (var i = m.start; i < m.end; i++) {
          if (used[i]) {
            overlaps = true;
            break;
          }
        }
        if (overlaps) continue;
        final result = convert(m);
        if (result == null) continue;
        final (date, precision, ambiguous) = result;
        if ((date.year - today.year).abs() > 15) continue;
        for (var i = m.start; i < m.end; i++) {
          used[i] = true;
        }
        found.add(_RawDate(date, precision, m[0]!, ambiguous, m.start, m.end - m.start, needsLabel));
      }
    }

    scan(_ymd, (m) => _day(_int(m, 'y'), _int(m, 'a'), _int(m, 'b')));
    scan(_dayMonthNameYear, (m) => _day(_year(m.namedGroup('y')!), _monthNumbers[m.namedGroup('m')]!, _int(m, 'd')));
    scan(_monthNameDayYear, (m) => _day(_int(m, 'y'), _monthNumbers[m.namedGroup('m')]!, _int(m, 'd')));
    scan(_numeric3, (m) => _fromNumeric3(m, order));
    scan(_compact8, (m) => _fromCompact8(m.namedGroup('d')!, order));
    scan(_monthNameYear, (m) => _month(_year(m.namedGroup('y')!), _monthNumbers[m.namedGroup('m')]!));
    scan(_yearMonth, (m) => _month(_int(m, 'y'), _int(m, 'm')));
    scan(_monthYear4, (m) => _month(_int(m, 'y'), _int(m, 'm')));
    scan(_monthYear2, (m) => _month(_year(m.namedGroup('y')!), _int(m, 'm')), needsLabel: true);
    scan(_compact6, (m) => _fromCompact6(m.namedGroup('d')!, order), needsLabel: true);
    return found;
  }

  static _Conv? _fromNumeric3(RegExpMatch m, DateOrder order) {
    final a = _int(m, 'a');
    final b = _int(m, 'b');
    final c = m.namedGroup('c')!;

    if (order == DateOrder.ymd && c.length == 2) return _day(_year(m.namedGroup('a')!), b, int.parse(c));

    final year = _year(c);
    final ambiguous = a <= 12 && b <= 12 && a != b;
    final (day, month) = order == DateOrder.mdy ? (b, a) : (a, b);
    var date = _valid(year, month, day);
    if (date == null && !ambiguous) date = _valid(year, day, month); // e.g. 25/12 under MDY can only be day-first
    return date == null ? null : (date, DatePrecision.day, ambiguous);
  }

  static _Conv? _fromCompact8(String d, DateOrder order) {
    if (d.startsWith('20')) {
      final ymd = _valid(int.parse(d.substring(0, 4)), int.parse(d.substring(4, 6)), int.parse(d.substring(6)));
      if (ymd != null) return (ymd, DatePrecision.day, false);
    }
    final a = int.parse(d.substring(0, 2));
    final b = int.parse(d.substring(2, 4));
    final year = int.parse(d.substring(4));
    final ambiguous = a <= 12 && b <= 12 && a != b;
    final date = order == DateOrder.mdy ? _valid(year, a, b) : _valid(year, b, a);
    return date == null ? null : (date, DatePrecision.day, ambiguous);
  }

  static _Conv? _fromCompact6(String d, DateOrder order) {
    final p1 = int.parse(d.substring(0, 2));
    final p2 = int.parse(d.substring(2, 4));
    final p3 = int.parse(d.substring(4));
    if (order == DateOrder.ymd) return _day(2000 + p1, p2, p3);
    final ambiguous = p1 <= 12 && p2 <= 12 && p1 != p2;
    final date = order == DateOrder.mdy ? _valid(2000 + p3, p1, p2) : _valid(2000 + p3, p2, p1);
    return date == null ? null : (date, DatePrecision.day, ambiguous);
  }

  static _Conv? _day(int year, int month, int day) {
    final d = _valid(year, month, day);
    return d == null ? null : (d, DatePrecision.day, false);
  }

  static _Conv? _month(int year, int month) {
    if (month < 1 || month > 12 || year < 2000 || year > 2099) return null;
    return (Ymd(year, month, _daysInMonth(year, month)), DatePrecision.month, false);
  }

  static int _int(RegExpMatch m, String group) => int.parse(m.namedGroup(group)!);

  static int _year(String y) => y.length == 2 ? 2000 + int.parse(y) : int.parse(y);

  static bool _isDigit(String c) => c.codeUnitAt(0) >= 48 && c.codeUnitAt(0) <= 57;

  static bool _digitOrSep(String c) => _isDigit(c) || c == '/' || c == '.' || c == '-';

  static bool _otherLetter(String c) {
    final u = c.codeUnitAt(0);
    return u >= 65 && u <= 90 && c != 'O' && c != 'I' && c != 'L';
  }

  /// Upper-cases, tidies separators and fixes common OCR confusions inside numbers (O→0, I/L/|→1).
  static String normalize(String text) {
    var s = text.toUpperCase().replaceAll('\r', '\n').replaceAll('\\', '/');
    s = s.replaceAllMapped(RegExp(r'[ \t]*([./\-])[ \t]*'), (m) => m[1]!);
    s = s.replaceAll(RegExp(r'[ \t]+'), ' ');
    // OCR sometimes runs two dates together: "15/08/202716/08/2026" -> "15/08/2027 16/08/2026".
    s = s.replaceAllMapped(
        RegExp(r'(\d{1,2}[./\-]\d{1,2}[./\-]20\d{2})(?=\d{1,2}[./\-]\d{1,2}[./\-]\d{2})'), (m) => '${m[1]} ');
    // ...or reads the slash between two compact dates as a 1 or 7: "04082027105082026A" -> "04082027/05082026A".
    s = s.replaceAllMapped(RegExp(r'(?<!\d)([0-3]\d[01]\d20\d{2})[17]([0-3]\d[01]\d20\d{2})(?!\d)'),
        (m) => '${m[1]}/${m[2]}');

    final chars = s.split('');
    // Digits in the word (run of non-spaces) around each position: "O4O82O27/O5O82O26A" is mostly digits.
    final digitsInWord = List<int>.filled(chars.length, 0);
    for (var i = 0; i < chars.length;) {
      if (chars[i].trim().isEmpty) {
        i++;
        continue;
      }
      var j = i;
      while (j < chars.length && chars[j].trim().isNotEmpty) {
        j++;
      }
      final digits = chars.sublist(i, j).where(_isDigit).length;
      for (var k = i; k < j; k++) {
        digitsInWord[k] = digits;
      }
      i = j;
    }

    for (var pass = 0; pass < 2; pass++) {
      for (var i = 0; i < chars.length; i++) {
        final c = chars[i];
        if (c != 'O' && c != 'I' && c != 'L' && c != '|') continue;
        final prev = i > 0 ? chars[i - 1] : ' ';
        final next = i < chars.length - 1 ? chars[i + 1] : ' ';
        // Between digits ("1O/O6") or, inside a word that is mostly a number, next to a digit at its edge
        // ("O4O82O27"). Never next to another letter, so "LOT", "OIL" and "1L" stay as they are.
        final between = _digitOrSep(prev) && _digitOrSep(next) && (_isDigit(prev) || _isDigit(next));
        final edgeOfNumber = digitsInWord[i] >= 4 &&
            (_isDigit(prev) || _isDigit(next)) &&
            !_otherLetter(prev) &&
            !_otherLetter(next);
        if (between || edgeOfNumber) chars[i] = c == 'O' ? '0' : '1';
      }
    }
    return chars.join();
  }
}

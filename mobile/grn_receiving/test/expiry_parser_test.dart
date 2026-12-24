// Same cases as tests/Grn.Gateway.Tests/ExpiryParserTests.cs: the phone and the server must agree.
import 'package:flutter_test/flutter_test.dart';
import 'package:grn_receiving/expiry/expiry_parser.dart';

const today = Ymd(2026, 12, 3);

ParseOptions dmy([int? shelfLife]) =>
    ParseOptions(today: today, order: DateOrder.dmy, orderKnown: true, shelfLifeDays: shelfLife);

void main() {
  group('labeled expiry', () {
    final cases = {
      'EXP 12/05/2027': const Ymd(2027, 5, 12),
      'EXP: 12.05.27': const Ymd(2027, 5, 12),
      'Exp Date 12-05-2027': const Ymd(2027, 5, 12),
      'EXP12/05/2027': const Ymd(2027, 5, 12),
      'BEST BEFORE 31 DEC 2027': const Ymd(2027, 12, 31),
      'BB 2027-11-30': const Ymd(2027, 11, 30),
      'USE BY 20270512': const Ymd(2027, 5, 12),
      'EXP 25/12/2027': const Ymd(2027, 12, 25),
      'TARIKH LUPUT: 15 OGOS 2027': const Ymd(2027, 8, 15),
      'LUPUT 01 MAC 2028': const Ymd(2028, 3, 1),
      'تاريخ الانتهاء: 12/05/2027': const Ymd(2027, 5, 12),
      'EXP MAY 12, 2027': const Ymd(2027, 5, 12),
      'EXP 12 / 05 / 2027': const Ymd(2027, 5, 12),
    };
    cases.forEach((text, expected) {
      test(text, () {
        final r = ExpiryParser.parse(text, dmy());
        expect(r.expiryDate, expected);
        expect(r.origin, ExpiryOrigin.printed);
        expect(r.confidence, greaterThanOrEqualTo(0.9));
      });
    });
  });

  group('month-only dates use the last day of the month', () {
    final cases = {
      'EXP: MAY 2027': const Ymd(2027, 5, 31),
      'EXP 05/2027': const Ymd(2027, 5, 31),
      'EXP 02/28': const Ymd(2028, 2, 29),
      'BB 2027-06': const Ymd(2027, 6, 30),
    };
    cases.forEach((text, expected) {
      test(text, () {
        final r = ExpiryParser.parse(text, dmy());
        expect(r.expiryDate, expected);
        expect(r.precision, DatePrecision.month);
      });
    });
  });

  test('picks expiry over manufacture', () {
    final r = ExpiryParser.parse('MFG 01/06/2026\nEXP 01/06/2028', dmy());
    expect(r.expiryDate, const Ymd(2028, 6, 1));
    expect(r.manufactureDate, const Ymd(2026, 6, 1));
  });

  test('manufacture label is not taken from the previous date', () {
    final r = ExpiryParser.parse('PROD 10/10/2026 EXP 10/10/2027', dmy());
    expect(r.expiryDate, const Ymd(2027, 10, 10));
    expect(r.manufactureDate, const Ymd(2026, 10, 10));
  });

  test('two unlabeled dates take the later as expiry', () {
    final r = ExpiryParser.parse('12.05.26 15.05.28', dmy());
    expect(r.expiryDate, const Ymd(2028, 5, 15));
    expect(r.manufactureDate, const Ymd(2026, 5, 12));
    expect(r.origin, ExpiryOrigin.inferred);
    expect(r.confidence, lessThan(0.9));
  });

  test('derives expiry from a labeled manufacture date and shelf life', () {
    final r = ExpiryParser.parse('MFG 12/01/2026', dmy(365));
    expect(r.expiryDate, const Ymd(2027, 1, 12));
    expect(r.origin, ExpiryOrigin.derivedFromManufacture);
    expect(r.confidence, greaterThanOrEqualTo(0.7));
  });

  test('manufacture only without shelf life gives no expiry', () {
    final r = ExpiryParser.parse('MFG 12/01/2026', dmy());
    expect(r.expiryDate, isNull);
    expect(r.manufactureDate, const Ymd(2026, 1, 12));
  });

  test('a single past unlabeled date is treated as manufacture', () {
    final r = ExpiryParser.parse('01/03/2026', dmy(540));
    expect(r.manufactureDate, const Ymd(2026, 3, 1));
    expect(r.expiryDate, const Ymd(2026, 3, 1).addDays(540));
    expect(r.confidence, lessThan(0.7));
  });

  test('swappable day and month is flagged when the supplier format is unknown', () {
    final r = ExpiryParser.parse('EXP 03/04/27', const ParseOptions(today: today));
    expect(r.expiryDate, const Ymd(2027, 4, 3));
    expect(r.ambiguousOrder, isTrue);
    expect(r.confidence, lessThan(0.8));
  });

  test('supplier template resolves day and month', () {
    final r = ExpiryParser.parse(
        'EXP 03/04/27', const ParseOptions(today: today, order: DateOrder.mdy, orderKnown: true));
    expect(r.expiryDate, const Ymd(2027, 3, 4));
    expect(r.ambiguousOrder, isFalse);
  });

  test('printed format hint resolves day and month', () {
    final r = ExpiryParser.parse('EXP (MM/DD/YY): 03/04/27', const ParseOptions(today: today));
    expect(r.expiryDate, const Ymd(2027, 3, 4));
    expect(r.ambiguousOrder, isFalse);
  });

  test('day greater than 12 is not ambiguous', () {
    final r = ExpiryParser.parse('EXP 25/04/27', const ParseOptions(today: today));
    expect(r.expiryDate, const Ymd(2027, 4, 25));
    expect(r.ambiguousOrder, isFalse);
  });

  test('fixes letter O read instead of zero', () {
    expect(ExpiryParser.parse('EXP 1O/O6/2O27', dmy()).expiryDate, const Ymd(2027, 6, 10));
  });

  test('does not turn product text into digits', () {
    expect(ExpiryParser.normalize('Sunflower Oil 1L EXP 10/06/2027'), 'SUNFLOWER OIL 1L EXP 10/06/2027');
  });

  test('ignores lot numbers that look like dates', () {
    final r = ExpiryParser.parse('LOT 240512\nEXP 12/12/2027', dmy());
    expect(r.expiryDate, const Ymd(2027, 12, 12));
    expect(r.candidates, hasLength(1));
  });

  test('accepts a compact six-digit date next to a label', () {
    expect(ExpiryParser.parse('EXP 120527', dmy()).expiryDate, const Ymd(2027, 5, 12));
  });

  test('invalid calendar date is ignored', () {
    expect(ExpiryParser.parse('EXP 31/02/2027', dmy()).expiryDate, isNull);
  });

  for (final text in ['', 'NET WT 500G', 'KEEP REFRIGERATED']) {
    test('no date in "$text"', () {
      final r = ExpiryParser.parse(text, dmy());
      expect(r.expiryDate, isNull);
      expect(r.confidence, 0);
    });
  }

  // Real carton (Snickers): labels as column headings, dates on the line below in the same order.
  for (final text in [
    'BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY)\nLOT15/08/2027 16/08/2026 18:05',
    'BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY) LOT15/08/2027 16/08/2026 18:05',
    'BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY)\nL0T15/08/2027\n16/08/2026\n18:05',
    // What the server OCR actually read from the photo: the two dates run together.
    'SNICKER\nPEANUTS, CARAMEL AND SOFT NOUGAT COVERED IN MILK CHO\n8 x(24x 51gBARS)\n'
        'BEST BEFORE (DD/MM/YYYY)/PRODUCTION DATE (DD/MM/YYYY)\nLOT15/08/202716/08/2026 18:05',
  ]) {
    test('column headings with dates below: ${text.replaceAll('\n', ' | ')}', () {
      final r = ExpiryParser.parse(text, const ParseOptions(today: today, shelfLifeDays: 730));
      expect(r.expiryDate, const Ymd(2027, 8, 15));
      expect(r.manufactureDate, const Ymd(2026, 8, 16));
      expect(r.origin, isNot(ExpiryOrigin.derivedFromManufacture));
      expect(r.ambiguousOrder, isFalse);
    });
  }

  test('headings matched to dates in order', () {
    final r = ExpiryParser.parse('MFG DATE   EXP DATE\n01/06/2026 01/06/2028', dmy(365));
    expect(r.expiryDate, const Ymd(2028, 6, 1));
    expect(r.manufactureDate, const Ymd(2026, 6, 1));
    expect(r.origin, ExpiryOrigin.printed);
  });

  test('swapped labels are corrected', () {
    final r = ExpiryParser.parse('BEST BEFORE / PRODUCTION DATE\n16/08/2026 15/08/2027', dmy(730));
    expect(r.expiryDate, const Ymd(2027, 8, 15));
    expect(r.manufactureDate, const Ymd(2026, 8, 16));
  });

  test('a future manufacture date is not used to derive expiry', () {
    final r = ExpiryParser.parse('MFG 15/08/2027', dmy(730));
    expect(r.expiryDate, isNot(const Ymd(2029, 8, 14)));
    expect(r.manufactureDate, isNull);
  });

  // Real carton (M&M's): headings, then a LOT line, then two 8-digit dates.
  for (final text in [
    'BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY)\nLOT 632CZHUA00\n04082027/05082026A',
    'BEST BEFORE (DD/MM/YYYY) / PRODUCTION DATE (DD/MM/YYYY)\nLOT 632CZHUA00\nO4O82O27/O5O82O26A',
    "peanut\nm&m's\nBEST BEFORE (DD/MM/YYYY)/ PRODUCTION DATE (DD/MM/YYYY)\nLOT 632CZHUA00 04082027/05082026A",
    "peanut\nm&m's\nBEFORE (DD/MM/YYYY)/PRODUCTION DATE (DD/MM/YYYY)\nLOT 632CZHUA0O\n04082027105082026A\nFrench's",
    "peanut\nm&ms\nFORE (DD/MM/YYYY)/PRODUCTION DATE (DD/MM/YYYY)\nLOT 632CZHUA00\n04082027105082026A\nFrench's\nTHIS\nSIDEU\nSINCE 1804\nFH1",
  ]) {
    test('headings, LOT line, compact dates: ${text.replaceAll('\n', ' | ')}', () {
      final r = ExpiryParser.parse(text, const ParseOptions(today: today, shelfLifeDays: 365));
      expect(r.expiryDate, const Ymd(2027, 8, 4));
      expect(r.manufactureDate, const Ymd(2026, 8, 5));
      expect(r.ambiguousOrder, isFalse);
      expect(r.origin, isNot(ExpiryOrigin.derivedFromManufacture));
    });
  }

  // Real carton (import sticker): the date, then "GUNA SEBELUM" (use before) under it.
  for (final text in [
    'GBACORP\n071127\nGUNA SEBELUM\n226g x 10',
    'Diimport oleh:\nGBA CORPORATION SDN. BHD. (562820-U)\nTmn Perindustrian Bukit Rahang Utama\n'
        '47100 Puchong, Selangor Darul Ehsan\n071127\nGUNA SEBELUM',
  ]) {
    test('label printed after the date: ${text.split('\n').first}', () {
      final r = ExpiryParser.parse(text, dmy());
      expect(r.expiryDate, const Ymd(2027, 11, 7));
      expect(r.origin, ExpiryOrigin.printed);
      expect(r.confidence, greaterThanOrEqualTo(0.9));
    });
  }

  test('a label followed by its own date is not taken by the date before it', () {
    expect(ExpiryParser.parse('01/12/2026 EXP 12/05/2027', dmy()).expiryDate, const Ymd(2027, 5, 12));
  });

  test('letters read instead of digits are fixed only inside numbers', () {
    expect(ExpiryParser.normalize('LOT A2405'), 'LOT A2405');
    expect(ExpiryParser.normalize('SUNFLOWER OIL 1L X 12'), 'SUNFLOWER OIL 1L X 12');
    expect(ExpiryParser.normalize('O4O82O27/O5O82O26A'), '04082027/05082026A');
  });
}

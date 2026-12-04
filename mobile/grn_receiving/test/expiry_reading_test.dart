import 'package:flutter_test/flutter_test.dart';
import 'package:grn_receiving/data/models.dart';
import 'package:grn_receiving/expiry/expiry_parser.dart';
import 'package:grn_receiving/screens/receive_screen.dart';

const today = Ymd(2026, 12, 4);

ExpiryReading phoneRead(String text) => ExpiryReading(
      deviceText: text,
      device: ExpiryParser.parse(text, const ParseOptions(today: today, orderKnown: true)),
      server: null,
      minConfidence: 0.7,
      phoneTime: const Duration(milliseconds: 400),
    );

ScanResult serverRead(String date, {bool attention = false}) => ScanResult(
      scanId: 's',
      readerStatus: 'Read',
      expiryDate: Ymd.tryParse(date),
      confidence: 0.95,
      needsAttention: attention,
    );

void main() {
  test('the phone reading is shown at once, before the server answers', () {
    final r = phoneRead('EXP 12/05/2027');

    expect(r.date, const Ymd(2027, 5, 12));
    expect(r.source, 'Device');
    expect(r.needsAttention, isFalse);
    expect(r.serverTime, isNull);
  });

  test('the server reading replaces it when it arrives', () {
    final r = phoneRead('EXP 12/05/2027').withServer(serverRead('2027-05-12'), const Duration(seconds: 3));

    expect(r.source, 'Server');
    expect(r.disagree, isFalse);
    expect(r.needsAttention, isFalse);
    expect(r.phoneTime, const Duration(milliseconds: 400));
    expect(r.serverTime, const Duration(seconds: 3));
  });

  test('phone and server reading different dates asks the worker to check', () {
    final r = phoneRead('EXP 12/06/2027').withServer(serverRead('2027-05-12'), const Duration(seconds: 3));

    expect(r.date, const Ymd(2027, 5, 12)); // the server's reading is shown
    expect(r.disagree, isTrue);
    expect(r.needsAttention, isTrue);
  });

  test('server not reached: the phone reading stays', () {
    final r = phoneRead('EXP 12/05/2027').withServer(null, const Duration(seconds: 20));

    expect(r.date, const Ymd(2027, 5, 12));
    expect(r.source, 'Device');
    expect(r.server, isNull);
  });

  test('phone could not read: the server reading fills in when it arrives', () {
    final r = phoneRead('KEEP DRY');
    expect(r.date, isNull);

    final withServer = r.withServer(serverRead('2027-05-12'), const Duration(seconds: 3));
    expect(withServer.date, const Ymd(2027, 5, 12));
    expect(withServer.disagree, isFalse);
  });

  test('failures keep their reason for the screen', () {
    final phone = ExpiryReading(
      deviceText: '',
      device: ExpiryParser.parse('', const ParseOptions(today: today)),
      server: null,
      minConfidence: 0.7,
      phoneError: 'PlatformException(...)',
    );
    final r = phone.withServer(null, const Duration(seconds: 1), error: 'Access key refused');

    expect(r.phoneError, 'PlatformException(...)');
    expect(r.serverError, 'Access key refused');
  });
}

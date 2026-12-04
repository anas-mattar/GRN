// End-to-end against a running Grn.Gateway + Grn.MockApi. Skipped unless GATEWAY_URL is set:
//   GATEWAY_URL=http://localhost:5090 flutter test test/e2e_gateway_test.dart
// Add GATEWAY_KEY=<device key> when the gateway requires access keys (as the Docker setup does).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grn_receiving/data/api_client.dart';
import 'package:grn_receiving/data/local_store.dart';
import 'package:grn_receiving/expiry/expiry_parser.dart';
import 'package:grn_receiving/sync/sync_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

void main() {
  final gateway = Platform.environment['GATEWAY_URL'];
  final key = Platform.environment['GATEWAY_KEY'];
  const uuid = Uuid();

  test('offline work is sent when the server is reachable again', () async {
    sqfliteFfiInit();
    final tmp = await Directory.systemTemp.createTemp('grn_e2e');
    final store = await LocalStore.open(factory: databaseFactoryFfi, path: '${tmp.path}/e2e.db');
    final photo = '${tmp.path}/carton.jpg';
    await File(photo).writeAsBytes([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, ...'JFIF'.codeUnits, 0, 1, 2, 3]);

    var url = 'http://127.0.0.1:1'; // nothing listens here: the phone is "offline"
    final sync = SyncService(store: store, api: () => ApiClient(url, accessKey: key));

    // The worker reads the date on the phone, offline, and confirms.
    const text = 'MFG 01/12/2026\nEXP 12/05/2027';
    final device = ExpiryParser.parse(
        text, ParseOptions(today: Ymd.fromDateTime(DateTime.now()), order: DateOrder.dmy, orderKnown: true));
    expect(device.expiryDate, const Ymd(2027, 5, 12));

    LocalReceipt make(int cartons) => LocalReceipt(
          operationId: uuid.v4(),
          scanId: uuid.v4(),
          imagePath: photo,
          supplierId: 'SUP-001',
          itemId: 'ITM-1002',
          itemName: 'Sunflower Oil 1L',
          purchaseOrderId: 'PO-2026-0101',
          purchaseOrderNumber: 'PO-2026-0101',
          lineId: 2,
          cartons: cartons,
          capturedAt: DateTime.now(),
          createdAt: DateTime.now(),
          deviceText: text,
          deviceExpiryDate: device.expiryDate,
          confirmedExpiryDate: device.expiryDate,
          confirmedSource: 'Device',
          receivedBy: 'e2e',
        );

    await sync.saveReceipt(make(3));
    await sync.saveReceipt(make(2));
    await sync.syncNow();
    expect(sync.online, isFalse);
    expect(sync.pendingCount, 2);

    // Back on the WiFi.
    url = gateway!;
    await sync.syncNow();
    expect(sync.online, isTrue, reason: sync.lastError);
    expect(sync.bootstrap, isNotNull);

    final receipts = await store.receipts();
    for (final r in receipts) {
      expect(r.stage, UploadStage.submitted, reason: r.lastError);
      expect(r.serverStatus, 'Posted', reason: r.issues.map((i) => i.code).join(','));
      expect(r.grnLineId, isNotNull);
      expect(r.finalExpiryDate, const Ymd(2027, 5, 12));
    }

    // The refreshed purchase order now includes the 5 cartons; nothing is double-counted.
    final po = sync.bootstrap!.purchaseOrder('PO-2026-0101')!;
    final line = po.lines.firstWhere((l) => l.lineId == 2);
    expect(line.remainingCartons, 55);
    expect(sync.remainingCartons(po, line), 55);

    await store.close();
    await tmp.delete(recursive: true);
  }, skip: gateway == null ? 'Set GATEWAY_URL to run against a live gateway' : false);
}

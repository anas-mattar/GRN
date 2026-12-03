import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grn_receiving/data/local_store.dart';
import 'package:grn_receiving/expiry/expiry_parser.dart';
import 'package:grn_receiving/main.dart';
import 'package:grn_receiving/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_service_test.dart' show bootstrapJson;

class FakeTextReader implements TextReader {
  @override
  Future<String> readText(String imagePath) async => 'EXP 12/05/2027';
}

void main() {
  setUpAll(sqfliteFfiInit);

  testWidgets('purchase orders, lines and sent receipts render with cached data', (tester) async {
    SharedPreferences.setMockInitialValues({'serverUrl': 'http://127.0.0.1:1', 'workerName': 'w1'});
    late Services services;
    late Directory tmp;

    await tester.runAsync(() async {
      tmp = await Directory.systemTemp.createTemp('grn_ui');
      final store = await LocalStore.open(factory: databaseFactoryFfi, path: '${tmp.path}/ui.db');
      await store.saveBootstrap(bootstrapJson());
      await store.upsertReceipt(LocalReceipt(
        operationId: 'op-1',
        scanId: 's-1',
        imagePath: '${tmp.path}/missing.jpg',
        supplierId: 'SUP-001',
        itemId: 'ITM-1',
        itemName: 'Rice',
        purchaseOrderId: 'PO-1',
        purchaseOrderNumber: 'PO-1',
        lineId: 1,
        cartons: 4,
        capturedAt: DateTime.now(),
        createdAt: DateTime.now(),
        confirmedExpiryDate: const Ymd(2027, 5, 12),
        stage: UploadStage.submitted,
        serverStatus: 'PendingReview',
      ));
      services = Services(
        settings: Settings(await SharedPreferences.getInstance()),
        store: store,
        textReader: FakeTextReader(),
      );
      await services.sync.load();
    });

    await tester.pumpWidget(GrnApp(services: services, backgroundSync: false));
    await tester.pump();

    expect(find.text('Purchase orders'), findsOneWidget);
    expect(find.text('PO-1'), findsOneWidget);

    await tester.tap(find.text('PO-1'));
    await tester.pumpAndSettle();
    expect(find.text('Rice'), findsOneWidget);
    expect(find.text('46 left'), findsOneWidget); // 50 on the server minus 4 saved on the phone

    await tester.tap(find.text('Rice'));
    await tester.pumpAndSettle();
    expect(find.text('Photograph the expiry date on the carton'), findsOneWidget);
    expect(find.text('Photograph each carton separately.'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Sent receipts'));
    await tester.pumpAndSettle();
    expect(find.text('Rice · 4 cartons'), findsOneWidget);
    expect(find.text('In review'), findsOneWidget);
    expect(find.textContaining('12 May 2027'), findsOneWidget);

    // Stop the app's timers before the test ends.
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      await services.store.close();
      await tmp.delete(recursive: true);
    });
  });
}

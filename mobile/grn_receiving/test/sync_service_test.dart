import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grn_receiving/data/api_client.dart';
import 'package:grn_receiving/data/local_store.dart';
import 'package:grn_receiving/expiry/expiry_parser.dart';
import 'package:grn_receiving/sync/sync_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> bootstrapJson() => {
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'defaultDateOrder': 'DMY',
      'minConfidence': 0.7,
      'suppliers': [
        {'id': 'SUP-001', 'code': 'A', 'name': 'Supplier A', 'dateOrder': 'DMY', 'dateOrderConfigured': true}
      ],
      'purchaseOrders': [
        {
          'id': 'PO-1',
          'number': 'PO-1',
          'supplierId': 'SUP-001',
          'status': 'Open',
          'lines': [
            {
              'lineId': 1,
              'itemId': 'ITM-1',
              'itemSku': 'SKU',
              'itemName': 'Rice',
              'orderedCartons': 50,
              'receivedCartons': 0,
              'remainingCartons': 50
            }
          ]
        }
      ],
      'items': [
        {'id': 'ITM-1', 'sku': 'SKU', 'name': 'Rice', 'unitsPerCarton': 4, 'shelfLifeDays': 730}
      ],
    };

http.Response json(int status, Object body) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  late Directory tmp;
  late LocalStore store;
  late String photo;

  setUpAll(sqfliteFfiInit);

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('grn_test');
    store = await LocalStore.open(factory: databaseFactoryFfi, path: '${tmp.path}/test.db');
    photo = '${tmp.path}/p.jpg';
    await File(photo).writeAsBytes([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]);
  });

  tearDown(() async {
    await store.close();
    await tmp.delete(recursive: true);
  });

  LocalReceipt receipt({String op = 'op-1', int cartons = 5}) => LocalReceipt(
        operationId: op,
        scanId: 'scan-$op',
        imagePath: photo,
        supplierId: 'SUP-001',
        itemId: 'ITM-1',
        itemName: 'Rice',
        purchaseOrderId: 'PO-1',
        purchaseOrderNumber: 'PO-1',
        lineId: 1,
        cartons: cartons,
        capturedAt: DateTime.now(),
        createdAt: DateTime.now(),
        deviceText: 'EXP 12/05/2027',
        deviceExpiryDate: const Ymd(2027, 5, 12),
        confirmedExpiryDate: const Ymd(2027, 5, 12),
        confirmedSource: 'Device',
        receivedBy: 'w1',
      );

  test('offline: the receipt stays queued on the phone', () async {
    final sync = SyncService(
      store: store,
      api: () => ApiClient('http://server', client: MockClient((_) => throw const SocketException('no route'))),
    );
    await sync.saveReceipt(receipt());
    await sync.syncNow();

    expect(sync.online, isFalse);
    final r = (await store.receipts()).single;
    expect(r.stage, UploadStage.scanPending);
    expect(sync.pendingCount, 1);
  });

  test('online: photo then receipt are sent, and the line remaining is reduced until the data refreshes', () async {
    final calls = <String>[];
    final sync = SyncService(
      store: store,
      api: () => ApiClient('http://server', client: MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        if (req.url.path == '/api/v1/scans') {
          expect(req.headers['content-type'], startsWith('multipart/form-data'));
          return json(201, {'scanId': 'scan-op-1', 'readerStatus': 'Read', 'expiryDate': '2027-05-12'});
        }
        if (req.url.path == '/api/v1/receipts') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          expect(body['operationId'], 'op-1');
          expect(body['confirmedExpiryDate'], '2027-05-12');
          expect(body['cartons'], 5);
          return json(201, {'status': 'Posted', 'finalExpiryDate': '2027-05-12', 'grnLineId': 'GRN-1', 'issues': []});
        }
        if (req.url.path == '/api/v1/sync/bootstrap') return json(200, bootstrapJson());
        return json(404, {'code': 'X', 'message': 'unexpected'});
      })),
    );

    // Data cached before the receipt was posted.
    await store.saveBootstrap(bootstrapJson());
    await sync.load();
    final po = sync.bootstrap!.purchaseOrders.single;

    await store.upsertReceipt(receipt());
    await sync.load();
    expect(sync.remainingCartons(po, po.lines.single), 45);

    await sync.syncNow(refreshData: false);
    expect(calls, ['POST /api/v1/scans', 'POST /api/v1/receipts']);
    final r = (await store.receipts()).single;
    expect(r.stage, UploadStage.submitted);
    expect(r.serverStatus, 'Posted');
    expect(r.grnLineId, 'GRN-1');
    // Posted after the cached snapshot: still subtracted, the cached PO does not include it.
    expect(sync.remainingCartons(po, po.lines.single), 45);
  });

  test('a lost photo on the server is uploaded again', () async {
    var scans = 0;
    final sync = SyncService(
      store: store,
      api: () => ApiClient('http://server', client: MockClient((req) async {
        if (req.url.path == '/api/v1/scans') {
          scans++;
          return json(201, {'scanId': 'scan-op-1', 'readerStatus': 'Read'});
        }
        if (req.url.path == '/api/v1/receipts') {
          return scans < 2
              ? json(404, {'code': 'SCAN_NOT_FOUND', 'message': 'upload first'})
              : json(201, {'status': 'Queued', 'issues': []});
        }
        return json(503, {'code': 'DOWN', 'message': 'x'});
      })),
    );
    await store.upsertReceipt(receipt());
    await sync.syncNow(refreshData: false); // scan, receipt -> 404, back to scanPending
    await sync.syncNow(refreshData: false); // scan again, receipt accepted
    final r = (await store.receipts()).single;
    expect(scans, 2);
    expect(r.serverStatus, 'Queued');
  });

  test('server errors are retried; refused data is marked failed', () async {
    var down = true;
    final sync = SyncService(
      store: store,
      api: () => ApiClient('http://server', client: MockClient((req) async {
        if (down) return json(503, {'code': 'INVENTORY_UNAVAILABLE', 'message': 'down'});
        return json(400, {'code': 'VALIDATION_ERROR', 'message': 'cartons must be greater than zero.'});
      })),
    );
    await store.upsertReceipt(receipt());

    await sync.syncNow(refreshData: false);
    var r = (await store.receipts()).single;
    expect(r.stage, UploadStage.scanPending);
    expect(r.attempts, 1);

    down = false;
    await sync.syncNow(refreshData: false);
    r = (await store.receipts()).single;
    expect(r.stage, UploadStage.failed);
    expect(r.lastError, contains('VALIDATION_ERROR'));
  });

  test('submitted receipts are followed until they settle', () async {
    var status = 'Received';
    final sync = SyncService(
      store: store,
      api: () => ApiClient('http://server', client: MockClient((req) async {
        if (req.url.path == '/api/v1/receipts/status') {
          expect(jsonDecode(req.body), {'operationIds': ['op-1']});
          return http.Response(
              jsonEncode([
                {
                  'operationId': 'op-1',
                  'status': status,
                  'issues': [
                    if (status == 'PendingReview') {'code': 'BATCH_MISMATCH', 'severity': 'Review', 'message': 'x'}
                  ]
                }
              ]),
              200,
              headers: {'content-type': 'application/json'});
        }
        return json(503, {'code': 'X', 'message': 'x'});
      })),
    );
    await store.upsertReceipt(receipt()..stage = UploadStage.submitted..serverStatus = 'Received');

    status = 'PendingReview';
    await sync.syncNow(refreshData: false);
    var r = (await store.receipts()).single;
    expect(r.serverStatus, 'PendingReview');
    expect(r.issues.single.code, 'BATCH_MISMATCH');
    expect(sync.reviewCount, 1);

    status = 'Posted';
    await sync.syncNow(refreshData: false);
    r = (await store.receipts()).single;
    expect(r.isFinal, isTrue);
  });

  test('a refused access key keeps receipts queued and is reported', () async {
    String? sentKey;
    final sync = SyncService(
      store: store,
      api: () => ApiClient('http://server', accessKey: 'wrong-key', client: MockClient((req) async {
        sentKey = req.headers['X-Api-Key'];
        return json(401, {'code': 'UNAUTHORIZED', 'message': 'Missing or wrong access key.'});
      })),
    );
    await store.upsertReceipt(receipt());

    await sync.syncNow();

    expect(sentKey, 'wrong-key');
    expect(sync.accessDenied, isTrue);
    final r = (await store.receipts()).single;
    expect(r.stage, UploadStage.scanPending); // not marked failed
  });
}

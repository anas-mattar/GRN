import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../expiry/expiry_parser.dart';
import 'models.dart';

/// Where a locally saved receipt is in its trip to the server.
enum UploadStage {
  /// The photo has not reached the server yet.
  scanPending,

  /// The photo is on the server; the receipt itself has not been accepted yet.
  receiptPending,

  /// The server has the receipt; see [LocalReceipt.serverStatus].
  submitted,

  /// The server refused the data and retrying will not help (see [LocalReceipt.lastError]).
  failed,
}

/// One receipt as kept on the phone, from the moment the worker confirms it until the server settles it.
class LocalReceipt {
  LocalReceipt({
    required this.operationId,
    required this.scanId,
    required this.imagePath,
    required this.supplierId,
    required this.itemId,
    required this.itemName,
    required this.purchaseOrderId,
    required this.purchaseOrderNumber,
    required this.lineId,
    required this.cartons,
    required this.capturedAt,
    required this.createdAt,
    this.deviceText,
    this.deviceExpiryDate,
    this.confirmedExpiryDate,
    this.confirmedSource,
    this.lotNumber,
    this.receivedBy,
    this.stage = UploadStage.scanPending,
    this.serverStatus,
    this.finalExpiryDate,
    this.grnLineId,
    this.issues = const [],
    this.lastError,
    this.attempts = 0,
    DateTime? updatedAt,
  }) : updatedAt = updatedAt ?? createdAt;

  final String operationId;
  final String scanId;
  String imagePath;
  final String supplierId;
  final String itemId;
  final String itemName;
  final String purchaseOrderId;
  final String purchaseOrderNumber;
  final int lineId;
  final int cartons;
  final DateTime capturedAt;
  final DateTime createdAt;
  final String? deviceText;
  final Ymd? deviceExpiryDate;

  /// The date shown to the worker and confirmed; null when nothing could be read (the server decides).
  final Ymd? confirmedExpiryDate;

  /// Device or Server.
  final String? confirmedSource;
  final String? lotNumber;
  final String? receivedBy;

  UploadStage stage;
  String? serverStatus;
  Ymd? finalExpiryDate;
  String? grnLineId;
  List<ReceiptIssue> issues;
  String? lastError;
  int attempts;
  DateTime updatedAt;

  /// Settled: nothing more will happen to it on the server.
  bool get isFinal => stage == UploadStage.failed || serverStatus == 'Posted' || serverStatus == 'Rejected';

  /// Cartons not yet included in the PO's received quantity on the server.
  bool get countsAsPending => stage != UploadStage.failed && serverStatus != 'Rejected';

  Map<String, Object?> toRow() => {
        'operation_id': operationId,
        'scan_id': scanId,
        'image_path': imagePath,
        'supplier_id': supplierId,
        'item_id': itemId,
        'item_name': itemName,
        'po_id': purchaseOrderId,
        'po_number': purchaseOrderNumber,
        'line_id': lineId,
        'cartons': cartons,
        'captured_at': capturedAt.toUtc().toIso8601String(),
        'created_at': createdAt.toUtc().toIso8601String(),
        'device_text': deviceText,
        'device_expiry': deviceExpiryDate?.toString(),
        'confirmed_expiry': confirmedExpiryDate?.toString(),
        'confirmed_source': confirmedSource,
        'lot_number': lotNumber,
        'received_by': receivedBy,
        'stage': stage.name,
        'server_status': serverStatus,
        'final_expiry': finalExpiryDate?.toString(),
        'grn_line_id': grnLineId,
        'issues_json': jsonEncode([for (final i in issues) i.toJson()]),
        'last_error': lastError,
        'attempts': attempts,
        'updated_at': updatedAt.toUtc().toIso8601String(),
      };

  factory LocalReceipt.fromRow(Map<String, Object?> r) => LocalReceipt(
        operationId: r['operation_id'] as String,
        scanId: r['scan_id'] as String,
        imagePath: r['image_path'] as String,
        supplierId: r['supplier_id'] as String,
        itemId: r['item_id'] as String,
        itemName: r['item_name'] as String,
        purchaseOrderId: r['po_id'] as String,
        purchaseOrderNumber: r['po_number'] as String,
        lineId: r['line_id'] as int,
        cartons: r['cartons'] as int,
        capturedAt: DateTime.parse(r['captured_at'] as String),
        createdAt: DateTime.parse(r['created_at'] as String),
        deviceText: r['device_text'] as String?,
        deviceExpiryDate: Ymd.tryParse(r['device_expiry'] as String?),
        confirmedExpiryDate: Ymd.tryParse(r['confirmed_expiry'] as String?),
        confirmedSource: r['confirmed_source'] as String?,
        lotNumber: r['lot_number'] as String?,
        receivedBy: r['received_by'] as String?,
        stage: UploadStage.values.byName(r['stage'] as String),
        serverStatus: r['server_status'] as String?,
        finalExpiryDate: Ymd.tryParse(r['final_expiry'] as String?),
        grnLineId: r['grn_line_id'] as String?,
        issues: [
          for (final i in jsonDecode(r['issues_json'] as String? ?? '[]') as List) ReceiptIssue.fromJson(i as Map<String, dynamic>)
        ],
        lastError: r['last_error'] as String?,
        attempts: r['attempts'] as int? ?? 0,
        updatedAt: DateTime.parse(r['updated_at'] as String),
      );
}

/// SQLite on the phone: the offline copy of purchase orders and the queue of receipts to send.
class LocalStore {
  LocalStore._(this._db);

  final Database _db;

  static Future<LocalStore> open({DatabaseFactory? factory, String? path}) async {
    final f = factory ?? databaseFactory;
    final dbPath = path ?? p.join(await f.getDatabasesPath(), 'grn_receiving.db');
    final db = await f.openDatabase(dbPath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute('CREATE TABLE cache (key TEXT PRIMARY KEY, json TEXT NOT NULL, updated_at TEXT NOT NULL)');
            await db.execute('''
              CREATE TABLE receipts (
                operation_id TEXT PRIMARY KEY, scan_id TEXT NOT NULL, image_path TEXT NOT NULL,
                supplier_id TEXT NOT NULL, item_id TEXT NOT NULL, item_name TEXT NOT NULL,
                po_id TEXT NOT NULL, po_number TEXT NOT NULL, line_id INTEGER NOT NULL, cartons INTEGER NOT NULL,
                captured_at TEXT NOT NULL, created_at TEXT NOT NULL,
                device_text TEXT, device_expiry TEXT, confirmed_expiry TEXT, confirmed_source TEXT,
                lot_number TEXT, received_by TEXT,
                stage TEXT NOT NULL, server_status TEXT, final_expiry TEXT, grn_line_id TEXT,
                issues_json TEXT NOT NULL DEFAULT '[]', last_error TEXT, attempts INTEGER NOT NULL DEFAULT 0,
                updated_at TEXT NOT NULL)''');
            await db.execute('CREATE INDEX ix_receipts_line ON receipts (po_id, line_id)');
          },
        ));
    return LocalStore._(db);
  }

  Future<void> saveBootstrap(Map<String, dynamic> json) => _db.insert(
        'cache',
        {'key': 'bootstrap', 'json': jsonEncode(json), 'updated_at': DateTime.now().toUtc().toIso8601String()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  /// The cached data and when this phone fetched it (phone clock, comparable with receipt times).
  Future<(Bootstrap, DateTime)?> loadBootstrap() async {
    final rows = await _db.query('cache', where: 'key = ?', whereArgs: ['bootstrap']);
    if (rows.isEmpty) return null;
    return (
      Bootstrap.fromJson(jsonDecode(rows.first['json'] as String) as Map<String, dynamic>),
      DateTime.parse(rows.first['updated_at'] as String),
    );
  }

  Future<void> upsertReceipt(LocalReceipt r) {
    r.updatedAt = DateTime.now();
    return _db.insert('receipts', r.toRow(), conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<LocalReceipt>> receipts({bool onlyOpen = false, int limit = 500}) async {
    final rows = await _db.query('receipts', orderBy: 'created_at DESC', limit: limit);
    final all = rows.map(LocalReceipt.fromRow).toList();
    return onlyOpen ? all.where((r) => !r.isFinal).toList() : all;
  }

  Future<List<LocalReceipt>> receiptsForLine(String purchaseOrderId, int lineId) async =>
      (await _db.query('receipts', where: 'po_id = ? AND line_id = ?', whereArgs: [purchaseOrderId, lineId]))
          .map(LocalReceipt.fromRow)
          .toList();

  Future<void> close() => _db.close();
}

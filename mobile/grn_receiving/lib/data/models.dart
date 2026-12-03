// Shapes of contract/gateway-openapi.json (the Grn.Gateway API used by the app).
import '../expiry/expiry_parser.dart';

class Supplier {
  Supplier({required this.id, required this.code, required this.name, required this.dateOrder, required this.dateOrderConfigured});

  final String id;
  final String code;
  final String name;
  final DateOrder dateOrder;

  /// False when the order is only the server's default guess: ambiguous dates must be flagged.
  final bool dateOrderConfigured;

  factory Supplier.fromJson(Map<String, dynamic> j) => Supplier(
        id: j['id'] as String,
        code: j['code'] as String? ?? '',
        name: j['name'] as String? ?? '',
        dateOrder: dateOrderFromApi(j['dateOrder'] as String?),
        dateOrderConfigured: j['dateOrderConfigured'] as bool? ?? false,
      );
}

class PoLine {
  PoLine({
    required this.lineId,
    required this.itemId,
    required this.itemSku,
    required this.itemName,
    required this.orderedCartons,
    required this.receivedCartons,
    required this.remainingCartons,
  });

  final int lineId;
  final String itemId;
  final String itemSku;
  final String itemName;
  final int orderedCartons;
  final int receivedCartons;
  final int remainingCartons;

  factory PoLine.fromJson(Map<String, dynamic> j) => PoLine(
        lineId: j['lineId'] as int,
        itemId: j['itemId'] as String,
        itemSku: j['itemSku'] as String? ?? '',
        itemName: j['itemName'] as String? ?? '',
        orderedCartons: j['orderedCartons'] as int? ?? 0,
        receivedCartons: j['receivedCartons'] as int? ?? 0,
        remainingCartons: j['remainingCartons'] as int? ?? 0,
      );
}

class PurchaseOrder {
  PurchaseOrder({required this.id, required this.number, required this.supplierId, required this.status, required this.lines});

  final String id;
  final String number;
  final String supplierId;
  final String status;
  final List<PoLine> lines;

  factory PurchaseOrder.fromJson(Map<String, dynamic> j) => PurchaseOrder(
        id: j['id'] as String,
        number: j['number'] as String? ?? j['id'] as String,
        supplierId: j['supplierId'] as String,
        status: j['status'] as String? ?? 'Open',
        lines: [for (final l in (j['lines'] as List? ?? const [])) PoLine.fromJson(l as Map<String, dynamic>)],
      );
}

class Item {
  Item({required this.id, required this.sku, required this.name, required this.unitsPerCarton, required this.shelfLifeDays});

  final String id;
  final String sku;
  final String name;
  final int unitsPerCarton;
  final int shelfLifeDays;

  factory Item.fromJson(Map<String, dynamic> j) => Item(
        id: j['id'] as String,
        sku: j['sku'] as String? ?? '',
        name: j['name'] as String? ?? '',
        unitsPerCarton: j['unitsPerCarton'] as int? ?? 0,
        shelfLifeDays: j['shelfLifeDays'] as int? ?? 0,
      );
}

/// Data cached on the phone for offline work (GET /api/v1/sync/bootstrap).
class Bootstrap {
  Bootstrap({
    required this.generatedAt,
    required this.defaultDateOrder,
    required this.minConfidence,
    required this.suppliers,
    required this.purchaseOrders,
    required this.items,
  });

  final DateTime generatedAt;
  final DateOrder defaultDateOrder;
  final double minConfidence;
  final List<Supplier> suppliers;
  final List<PurchaseOrder> purchaseOrders;
  final List<Item> items;

  Supplier? supplier(String id) => suppliers.where((s) => s.id == id).firstOrNull;
  Item? item(String id) => items.where((i) => i.id == id).firstOrNull;
  PurchaseOrder? purchaseOrder(String id) => purchaseOrders.where((p) => p.id == id).firstOrNull;

  factory Bootstrap.fromJson(Map<String, dynamic> j) => Bootstrap(
        generatedAt: DateTime.parse(j['generatedAt'] as String),
        defaultDateOrder: dateOrderFromApi(j['defaultDateOrder'] as String?),
        minConfidence: (j['minConfidence'] as num?)?.toDouble() ?? 0.7,
        suppliers: [for (final s in (j['suppliers'] as List? ?? const [])) Supplier.fromJson(s as Map<String, dynamic>)],
        purchaseOrders: [
          for (final p in (j['purchaseOrders'] as List? ?? const [])) PurchaseOrder.fromJson(p as Map<String, dynamic>)
        ],
        items: [for (final i in (j['items'] as List? ?? const [])) Item.fromJson(i as Map<String, dynamic>)],
      );
}

/// What the server read from a photo (POST /api/v1/scans).
class ScanResult {
  ScanResult({
    required this.scanId,
    required this.readerStatus,
    this.expiryDate,
    this.confidence,
    this.ambiguousDateOrder = false,
    this.needsAttention = true,
    this.expiryOrigin,
    this.notes = const [],
  });

  final String scanId;

  /// Pending, Read, NotFound, Unavailable or Failed.
  final String readerStatus;
  final Ymd? expiryDate;
  final double? confidence;
  final bool ambiguousDateOrder;
  final bool needsAttention;
  final String? expiryOrigin;
  final List<String> notes;

  bool get isRead => readerStatus == 'Read' && expiryDate != null;

  factory ScanResult.fromJson(Map<String, dynamic> j) => ScanResult(
        scanId: j['scanId'] as String,
        readerStatus: j['readerStatus'] as String? ?? 'Pending',
        expiryDate: Ymd.tryParse(j['expiryDate'] as String?),
        confidence: (j['confidence'] as num?)?.toDouble(),
        ambiguousDateOrder: j['ambiguousDateOrder'] as bool? ?? false,
        needsAttention: j['needsAttention'] as bool? ?? true,
        expiryOrigin: j['expiryOrigin'] as String?,
        notes: [for (final n in (j['notes'] as List? ?? const [])) n as String],
      );
}

class ReceiptIssue {
  ReceiptIssue(this.code, this.severity, this.message);

  final String code;
  final String severity;
  final String message;

  factory ReceiptIssue.fromJson(Map<String, dynamic> j) =>
      ReceiptIssue(j['code'] as String, j['severity'] as String? ?? 'Review', j['message'] as String? ?? '');

  Map<String, dynamic> toJson() => {'code': code, 'severity': severity, 'message': message};
}

/// Server state of a receipt (POST/GET /api/v1/receipts).
class ReceiptState {
  ReceiptState({required this.status, this.finalExpiryDate, this.grnLineId, this.issues = const [], this.lastError});

  /// Received, PendingReview, Queued, Posted or Rejected.
  final String status;
  final Ymd? finalExpiryDate;
  final String? grnLineId;
  final List<ReceiptIssue> issues;
  final String? lastError;

  factory ReceiptState.fromJson(Map<String, dynamic> j) => ReceiptState(
        status: j['status'] as String,
        finalExpiryDate: Ymd.tryParse(j['finalExpiryDate'] as String?),
        grnLineId: j['grnLineId'] as String?,
        issues: [for (final i in (j['issues'] as List? ?? const [])) ReceiptIssue.fromJson(i as Map<String, dynamic>)],
        lastError: j['lastError'] as String?,
      );
}

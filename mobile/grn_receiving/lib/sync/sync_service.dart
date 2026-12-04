import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../data/api_client.dart';
import '../data/local_store.dart';
import '../data/models.dart';

/// Sends queued receipts to the server, refreshes the offline data and follows receipts until they settle.
/// Every step is idempotent on the server (scanId, operationId), so a step cut off by a lost connection is
/// simply repeated on the next pass.
class SyncService extends ChangeNotifier {
  SyncService({required this.store, required this.api, this.photoRetention = const Duration(days: 7)});

  final LocalStore store;

  /// Creates a client for the current server address (it can change in settings).
  final ApiClient Function() api;

  /// Photos of settled receipts are deleted from the phone after this long (the server keeps a copy).
  final Duration photoRetention;

  Bootstrap? bootstrap;

  /// When this phone fetched [bootstrap], by the phone's clock.
  DateTime? bootstrapFetchedAt;
  List<LocalReceipt> receipts = const [];
  bool online = false;
  bool syncing = false;
  DateTime? lastSyncAt;
  String? lastError;

  /// The server refused the access key: nothing is sent until it is corrected in settings.
  bool accessDenied = false;

  bool _again = false;

  int get pendingCount => receipts.where((r) => !r.isFinal && r.stage != UploadStage.submitted).length;
  int get reviewCount => receipts.where((r) => r.serverStatus == 'PendingReview').length;

  Future<void> load() async {
    final cached = await store.loadBootstrap();
    bootstrap = cached?.$1;
    bootstrapFetchedAt = cached?.$2;
    receipts = await store.receipts();
    notifyListeners();
  }

  /// Cartons still to receive on a line: the server's figure minus cartons saved here that the
  /// cached purchase order does not include yet.
  int remainingCartons(PurchaseOrder po, PoLine line) {
    // Compared on the phone's clock: a receipt seen as Posted before the data was fetched is included in it.
    final snapshot = bootstrapFetchedAt;
    final local = receipts
        .where((r) => r.purchaseOrderId == po.id && r.lineId == line.lineId && r.countsAsPending)
        .where((r) => !(r.serverStatus == 'Posted' && snapshot != null && !r.updatedAt.isAfter(snapshot)))
        .fold<int>(0, (sum, r) => sum + r.cartons);
    final remaining = line.remainingCartons - local;
    return remaining < 0 ? 0 : remaining;
  }

  Future<void> saveReceipt(LocalReceipt receipt) async {
    await store.upsertReceipt(receipt);
    receipts = await store.receipts();
    notifyListeners();
    unawaited(syncNow());
  }

  /// One full pass: send what is queued, follow what is unsettled, then refresh the offline data.
  /// A call made while a pass is running asks for one more pass and waits for both to finish.
  Future<void> syncNow({bool refreshData = true}) {
    if (_running != null) {
      _again = true;
      _againRefresh |= refreshData;
      return _running!;
    }
    return _running = _run(refreshData);
  }

  Future<void>? _running;
  bool _againRefresh = false;

  Future<void> _run(bool refreshData) async {
    syncing = true;
    notifyListeners();
    try {
      var refresh = refreshData;
      do {
        _again = false;
        _againRefresh = false;
        await _pass(refresh);
        refresh = _againRefresh;
      } while (_again);
    } finally {
      _running = null;
      syncing = false;
      receipts = await store.receipts();
      notifyListeners();
    }
  }

  Future<void> _pass(bool refreshData) async {
    final api = this.api();
    try {
      final open = await store.receipts(onlyOpen: true);
      // Photos and receipts not yet accepted by the server: one at a time, in order.
      for (final r in open.where((r) => r.stage != UploadStage.submitted)) {
        await _advance(api, r);
      }
      // Receipts the server already has: their states in batches, one request per 200.
      await _followSubmitted(api, (await store.receipts(onlyOpen: true)).where((r) => r.stage == UploadStage.submitted).toList());
      if (refreshData) {
        final json = await api.getBootstrapJson();
        bootstrap = Bootstrap.fromJson(json);
        await store.saveBootstrap(json);
        bootstrapFetchedAt = DateTime.now();
      }
      online = true;
      accessDenied = false;
      lastError = null;
      lastSyncAt = DateTime.now();
      await _cleanupPhotos();
    } on OfflineException catch (e) {
      online = false;
      lastError = e.message;
    } on ApiException catch (e) {
      online = true;
      accessDenied = e.isAccessDenied;
      lastError = e.toString();
    } finally {
      api.close();
    }
  }

  Future<void> _advance(ApiClient api, LocalReceipt r) async {
    try {
      if (r.stage == UploadStage.scanPending) {
        if (!File(r.imagePath).existsSync()) {
          await _fail(r, 'The photo file is missing on this phone.');
          return;
        }
        await api.uploadScan(
            scanId: r.scanId, imagePath: r.imagePath, supplierId: r.supplierId, itemId: r.itemId, deviceText: r.deviceText);
        r.stage = UploadStage.receiptPending;
        r.lastError = null;
        await store.upsertReceipt(r);
      }

      if (r.stage == UploadStage.receiptPending) {
        final state = await api.createReceipt(
          operationId: r.operationId,
          scanId: r.scanId,
          purchaseOrderId: r.purchaseOrderId,
          lineId: r.lineId,
          cartons: r.cartons,
          confirmedExpiryDate: r.confirmedExpiryDate,
          confirmedSource: r.confirmedSource,
          lotNumber: r.lotNumber,
          capturedAt: r.capturedAt,
          receivedBy: r.receivedBy,
        );
        r.stage = UploadStage.submitted;
        _apply(r, state);
        await store.upsertReceipt(r);
        return;
      }

    } on ApiException catch (e) {
      // A wrong key is not this receipt's fault: stop the pass and keep everything queued.
      if (e.isAccessDenied) rethrow;
      if (e.isTransient) {
        r.attempts++;
        r.lastError = e.toString();
        await store.upsertReceipt(r);
      } else if (e.code == 'SCAN_NOT_FOUND') {
        r.stage = UploadStage.scanPending; // the server lost or never stored the photo: send it again
        await store.upsertReceipt(r);
      } else {
        await _fail(r, e.toString());
      }
    }
  }

  Future<void> _followSubmitted(ApiClient api, List<LocalReceipt> submitted) async {
    for (var i = 0; i < submitted.length; i += 200) {
      final batch = submitted.skip(i).take(200).toList();
      final states = await api.getReceiptStatuses([for (final r in batch) r.operationId]);
      for (final r in batch) {
        final state = states[r.operationId];
        if (state == null) {
          r.stage = UploadStage.receiptPending; // the server no longer knows it: send it again (idempotent)
        } else {
          _apply(r, state);
        }
        await store.upsertReceipt(r);
      }
    }
  }

  void _apply(LocalReceipt r, ReceiptState state) {
    r.serverStatus = state.status;
    r.finalExpiryDate = state.finalExpiryDate;
    r.grnLineId = state.grnLineId;
    r.issues = state.issues;
    r.lastError = state.lastError;
  }

  Future<void> _fail(LocalReceipt r, String error) async {
    r.stage = UploadStage.failed;
    r.lastError = error;
    await store.upsertReceipt(r);
  }

  Future<void> _cleanupPhotos() async {
    final cutoff = DateTime.now().subtract(photoRetention);
    for (final r in await store.receipts()) {
      if (r.isFinal && r.updatedAt.isBefore(cutoff) && r.imagePath.isNotEmpty) {
        final f = File(r.imagePath);
        if (f.existsSync()) f.deleteSync();
      }
    }
  }
}

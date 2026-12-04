import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../expiry/expiry_parser.dart';
import 'models.dart';

/// The server answered with an error body ({code, message}).
class ApiException implements Exception {
  ApiException(this.statusCode, this.code, this.message);

  final int statusCode;
  final String code;
  final String message;

  /// 5xx, 408 and 429: the same request may succeed later.
  bool get isTransient => statusCode >= 500 || statusCode == 408 || statusCode == 429;

  /// 401/403: the access key is missing or wrong. Nothing will work until it is fixed in settings.
  bool get isAccessDenied => statusCode == 401 || statusCode == 403;

  @override
  String toString() => '$code ($statusCode): $message';
}

/// The server could not be reached (no network, wrong address, timeout).
class OfflineException implements Exception {
  OfflineException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ApiClient {
  ApiClient(this.baseUrl, {this.accessKey, http.Client? client}) : _http = client ?? http.Client();

  final String baseUrl;

  /// Sent as X-Api-Key on every request when the server requires keys.
  final String? accessKey;
  final http.Client _http;

  Map<String, String> get _auth =>
      accessKey == null || accessKey!.isEmpty ? const {} : {'X-Api-Key': accessKey!};

  Uri _uri(String path) => Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}$path');

  /// Raw JSON so it can be cached as received; parse with [Bootstrap.fromJson].
  Future<Map<String, dynamic>> getBootstrapJson() =>
      _json(() => _http.get(_uri('/api/v1/sync/bootstrap'), headers: _auth), const Duration(seconds: 30));

  /// Uploads a photo. Idempotent on [scanId]: re-sending returns the first result.
  Future<ScanResult> uploadScan({
    required String scanId,
    required String imagePath,
    String? supplierId,
    String? itemId,
    String? deviceText,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    Future<http.Response> send() async {
      final request = http.MultipartRequest('POST', _uri('/api/v1/scans'))
        ..headers.addAll(_auth)
        ..fields['scanId'] = scanId
        ..files.add(await http.MultipartFile.fromPath('image', imagePath));
      if (supplierId != null) request.fields['supplierId'] = supplierId;
      if (itemId != null) request.fields['itemId'] = itemId;
      if (deviceText != null && deviceText.isNotEmpty) request.fields['deviceText'] = deviceText;
      return http.Response.fromStream(await _http.send(request));
    }

    return ScanResult.fromJson(await _json(send, timeout));
  }

  /// Idempotent on [operationId].
  Future<ReceiptState> createReceipt({
    required String operationId,
    required String scanId,
    required String purchaseOrderId,
    required int lineId,
    required int cartons,
    Ymd? confirmedExpiryDate,
    String? confirmedSource,
    String? lotNumber,
    DateTime? capturedAt,
    String? receivedBy,
  }) async {
    final body = jsonEncode({
      'operationId': operationId,
      'scanId': scanId,
      'purchaseOrderId': purchaseOrderId,
      'lineId': lineId,
      'cartons': cartons,
      'confirmedExpiryDate': confirmedExpiryDate?.toString(),
      'confirmedSource': confirmedSource,
      'lotNumber': lotNumber,
      'capturedAt': capturedAt?.toUtc().toIso8601String(),
      'receivedBy': receivedBy,
    });
    return ReceiptState.fromJson(await _json(
        () => _http.post(_uri('/api/v1/receipts'), headers: {'Content-Type': 'application/json', ..._auth}, body: body),
        const Duration(seconds: 45)));
  }

  /// Current state of several receipts in one call (at most 200 ids). Unknown ids are left out.
  Future<Map<String, ReceiptState>> getReceiptStatuses(List<String> operationIds) async {
    final response = await _send(
        () => _http.post(_uri('/api/v1/receipts/status'),
            headers: {'Content-Type': 'application/json', ..._auth}, body: jsonEncode({'operationIds': operationIds})),
        const Duration(seconds: 20));
    return {
      for (final r in jsonDecode(utf8.decode(response.bodyBytes)) as List)
        (r as Map<String, dynamic>)['operationId'] as String: ReceiptState.fromJson(r)
    };
  }

  Future<ReceiptState> getReceipt(String operationId) async =>
      ReceiptState.fromJson(
          await _json(() => _http.get(_uri('/api/v1/receipts/$operationId'), headers: _auth), const Duration(seconds: 15)));

  Future<Map<String, dynamic>> _json(Future<http.Response> Function() send, Duration timeout) async {
    final response = await _send(send, timeout);
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  /// Sends a request and returns a successful response, or throws [OfflineException] / [ApiException].
  Future<http.Response> _send(Future<http.Response> Function() send, Duration timeout) async {
    final http.Response response;
    try {
      response = await send().timeout(timeout);
    } on TimeoutException {
      throw OfflineException('The server did not answer in time.');
    } on SocketException catch (e) {
      throw OfflineException('Cannot reach the server: ${e.message}');
    } on http.ClientException catch (e) {
      throw OfflineException('Cannot reach the server: ${e.message}');
    } on HandshakeException catch (e) {
      throw OfflineException('Secure connection failed: ${e.message}');
    }

    final text = utf8.decode(response.bodyBytes);
    if (response.statusCode >= 200 && response.statusCode < 300) return response;
    Map<String, dynamic>? error;
    try {
      error = jsonDecode(text) as Map<String, dynamic>;
    } catch (_) {
      error = null; // not our {code, message} body, e.g. a proxy's HTML page
    }
    throw ApiException(
      response.statusCode,
      error?['code'] as String? ?? 'HTTP_${response.statusCode}',
      error?['message'] as String? ?? response.reasonPhrase ?? '',
    );
  }

  void close() => _http.close();
}

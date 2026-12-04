import 'dart:async';
import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../data/api_client.dart';
import '../data/local_store.dart';
import '../data/models.dart';
import '../expiry/expiry_parser.dart';
import '../services.dart';
import '../ui/labels.dart';

/// The date to show the worker for one photo, and where it came from.
class ExpiryReading {
  ExpiryReading({
    required this.deviceText,
    required this.device,
    required this.server,
    required this.minConfidence,
    this.phoneTime,
    this.serverTime,
    this.phoneError,
    this.serverError,
  });

  final String deviceText;
  final ParsedExpiry device;

  /// Null until the server answers (it is asked in the background), or when it cannot be reached.
  final ScanResult? server;
  final double minConfidence;

  /// How long each reading took, shown on screen so slow steps can be spotted.
  final Duration? phoneTime;
  final Duration? serverTime;

  /// Why a reading failed, shown on screen so the cause can be reported.
  final String? phoneError;
  final String? serverError;

  ExpiryReading withServer(ScanResult? server, Duration serverTime, {String? error}) => ExpiryReading(
        deviceText: deviceText,
        device: device,
        server: server,
        minConfidence: minConfidence,
        phoneTime: phoneTime,
        serverTime: serverTime,
        phoneError: phoneError,
        serverError: error,
      );

  /// Phone and server both read a date, and the dates differ.
  bool get disagree =>
      server?.isRead == true && device.expiryDate != null && server!.expiryDate != device.expiryDate;

  /// The server's reading wins when it has one; otherwise the phone's.
  Ymd? get date => server?.isRead == true ? server!.expiryDate : device.expiryDate;

  String? get source => server?.isRead == true ? 'Server' : (device.expiryDate != null ? 'Device' : null);

  DatePrecision get precision =>
      server?.isRead == true ? DatePrecision.day : (device.precision ?? DatePrecision.day);

  /// The worker should look again at the carton (or retake the photo) before confirming.
  bool get needsAttention =>
      disagree ||
      (server?.isRead == true
          ? server!.needsAttention
          : (device.expiryDate == null || device.ambiguousOrder || device.confidence < minConfidence));

  bool get derived =>
      server?.isRead == true ? server!.expiryOrigin == 'DerivedFromManufacture' : device.origin == ExpiryOrigin.derivedFromManufacture;
}

class ReceiveScreen extends StatefulWidget {
  const ReceiveScreen({super.key, required this.purchaseOrderId, required this.lineId});

  final String purchaseOrderId;
  final int lineId;

  @override
  State<ReceiveScreen> createState() => _ReceiveScreenState();
}

class _ReceiveScreenState extends State<ReceiveScreen> {
  static const _uuid = Uuid();
  final _lot = TextEditingController();

  String? _scanId;
  String? _photoPath;
  DateTime? _capturedAt;
  bool _reading = false;
  bool _uploaded = false;
  bool _serverPending = false;
  bool _saving = false;
  ExpiryReading? _result;
  int _savedCount = 0;

  @override
  void dispose() {
    _lot.dispose();
    super.dispose();
  }

  Future<void> _takePhoto() async {
    // Resize on the phone: enough detail for small print, small enough to upload quickly.
    final picked = await ImagePicker().pickImage(
      source: ImageSource.camera,
      maxWidth: 1600,
      maxHeight: 1600,
      imageQuality: 85,
    );
    if (picked == null || !mounted) return;

    final services = ServicesScope.of(context);
    final data = services.sync.bootstrap!;
    final po = data.purchaseOrder(widget.purchaseOrderId)!;
    final line = po.lines.firstWhere((l) => l.lineId == widget.lineId);
    final supplier = data.supplier(po.supplierId);
    final item = data.item(line.itemId);

    final scanId = _uuid.v4();
    final dir = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'photos'));
    await dir.create(recursive: true);
    final path = p.join(dir.path, '$scanId.jpg');
    await File(picked.path).copy(path);

    setState(() {
      _scanId = scanId;
      _photoPath = path;
      _capturedAt = DateTime.now();
      _reading = true;
      _uploaded = false;
      _serverPending = false;
      _result = null;
    });

    // 1. On the phone: works without a network, usually in well under a second.
    final phoneClock = Stopwatch()..start();
    var text = '';
    String? phoneError;
    try {
      text = await services.textReader.readText(path);
    } catch (e) {
      text = ''; // the server can still read the photo
      phoneError = _short(e);
    }
    final device = ExpiryParser.parse(
      text,
      ParseOptions(
        today: Ymd.fromDateTime(DateTime.now()),
        order: supplier?.dateOrder ?? data.defaultDateOrder,
        orderKnown: supplier?.dateOrderConfigured ?? false,
        shelfLifeDays: item?.shelfLifeDays,
      ),
    );

    if (!mounted || _scanId != scanId) return;
    setState(() {
      _reading = false;
      _serverPending = true;
      _result = ExpiryReading(
        deviceText: text,
        device: device,
        server: null,
        minConfidence: data.minConfidence,
        phoneTime: phoneClock.elapsed,
        phoneError: phoneError,
      );
    });

    // 2. The server checks the same photo in the background: the worker can confirm without waiting.
    // If it answers first, its reading replaces the phone's; if later, it still compares them when the
    // carton is submitted and sends any difference to a supervisor.
    unawaited(_checkWithServer(services, scanId, path, po.supplierId, line.itemId, text));
  }

  Future<void> _checkWithServer(
      Services services, String scanId, String path, String supplierId, String itemId, String deviceText) async {
    final serverClock = Stopwatch()..start();
    ScanResult? server;
    String? error;
    final api = services.api();
    try {
      server = await api.uploadScan(
        scanId: scanId,
        imagePath: path,
        supplierId: supplierId,
        itemId: itemId,
        deviceText: deviceText,
        // In the background, so a slow server costs the worker nothing; the sync retries after this anyway.
        timeout: const Duration(seconds: 60),
      );
    } on OfflineException catch (e) {
      error = serverClock.elapsed.inSeconds >= 55
          ? 'No answer within 60 s: the server may be busy or slow (${services.settings.serverUrl})'
          : '${e.message} (${services.settings.serverUrl})';
    } on ApiException catch (e) {
      // The sync will send the photo again; show why it failed now.
      error = e.isAccessDenied ? 'Access key refused: check it in Settings' : _short(e);
    } catch (e) {
      error = _short(e);
    } finally {
      api.close();
    }

    // The worker may already have confirmed this carton and photographed the next one.
    if (!mounted || _scanId != scanId || _result == null) return;
    setState(() {
      _serverPending = false;
      _uploaded = server != null;
      _result = _result!.withServer(server, serverClock.elapsed, error: error);
    });
  }

  static String _short(Object e) {
    final text = e.toString();
    return text.length > 200 ? '${text.substring(0, 200)}…' : text;
  }

  /// Saves this photo as one carton, then opens the camera for the next carton.
  Future<void> _confirm(PurchaseOrder po, PoLine line, int remaining) async {
    final services = ServicesScope.of(context);
    final r = _result!;
    setState(() => _saving = true);
    await services.sync.saveReceipt(LocalReceipt(
      operationId: _uuid.v4(),
      scanId: _scanId!,
      imagePath: _photoPath!,
      supplierId: po.supplierId,
      itemId: line.itemId,
      itemName: line.itemName,
      purchaseOrderId: po.id,
      purchaseOrderNumber: po.number,
      lineId: line.lineId,
      cartons: 1,
      capturedAt: _capturedAt!,
      createdAt: DateTime.now(),
      deviceText: r.deviceText,
      deviceExpiryDate: r.device.expiryDate,
      confirmedExpiryDate: r.date,
      confirmedSource: r.source,
      lotNumber: _lot.text.trim().isEmpty ? null : _lot.text.trim(), // kept for the next carton
      receivedBy: services.settings.workerName,
      stage: _uploaded ? UploadStage.receiptPending : UploadStage.scanPending,
    ));
    if (!mounted) return;
    setState(() {
      _saving = false;
      _savedCount++;
      _scanId = null;
      _photoPath = null;
      _result = null;
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('Carton $_savedCount saved'),
        duration: const Duration(seconds: 2),
      ));
    if (remaining > 1) await _takePhoto();
  }

  @override
  Widget build(BuildContext context) {
    final sync = ServicesScope.of(context).sync;
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final data = sync.bootstrap;
        final po = data?.purchaseOrder(widget.purchaseOrderId);
        final line = po?.lines.where((l) => l.lineId == widget.lineId).firstOrNull;
        if (po == null || line == null) {
          return Scaffold(appBar: AppBar(), body: const Center(child: Text('This line is no longer open.')));
        }
        final remaining = sync.remainingCartons(po, line);

        return Scaffold(
          appBar: AppBar(title: Text(line.itemName)),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text('${po.number} · ${line.itemSku}'),
              const SizedBox(height: 4),
              Text('${cartons(remaining)} left${_savedCount > 0 ? ' · $_savedCount saved now' : ''}',
                  style: Theme.of(context).textTheme.titleMedium),
              const Text('Photograph each carton separately.'),
              const SizedBox(height: 16),
              if (_photoPath == null) _cameraButton(remaining) else _photo(),
              if (_reading) ...[
                const SizedBox(height: 16),
                const Center(child: CircularProgressIndicator()),
                const SizedBox(height: 8),
                const Center(child: Text('Reading the date…')),
              ],
              if (_result != null) ...[
                const SizedBox(height: 16),
                _ReadingCard(reading: _result!, serverPending: _serverPending),
                const SizedBox(height: 16),
                TextField(
                  controller: _lot,
                  decoration: const InputDecoration(
                    labelText: 'Lot number (optional, kept for the next cartons)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _saving ? null : _takePhoto,
                        icon: const Icon(Icons.camera_alt_outlined),
                        label: const Text('Retake'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        onPressed: _saving || remaining == 0 ? null : () => _confirm(po, line, remaining),
                        icon: const Icon(Icons.check),
                        label: Text(_result!.date == null ? 'Send for server reading' : 'Confirm carton'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _cameraButton(int remaining) => SizedBox(
        height: 160,
        child: FilledButton.tonalIcon(
          onPressed: remaining == 0 ? null : _takePhoto,
          icon: const Icon(Icons.camera_alt, size: 40),
          label: Text(
            _savedCount == 0 ? 'Photograph the expiry date on the carton' : 'Photograph the next carton',
            textAlign: TextAlign.center,
          ),
        ),
      );

  Widget _photo() => ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.file(File(_photoPath!), height: 220, fit: BoxFit.cover),
      );
}

class _ReadingCard extends StatelessWidget {
  const _ReadingCard({required this.reading, required this.serverPending});

  final ExpiryReading reading;
  final bool serverPending;

  String _seconds(Duration d) => '${(d.inMilliseconds / 1000).toStringAsFixed(1)} s';

  Widget _status(ThemeData theme) {
    final parts = <String>[
      if (reading.phoneTime != null) 'Phone ${_seconds(reading.phoneTime!)}',
      if (reading.serverTime != null)
        reading.server == null ? 'Server not reached' : 'Server ${_seconds(reading.serverTime!)}',
    ];
    final errors = [
      if (reading.phoneError != null) 'Phone reading failed: ${reading.phoneError}',
      if (reading.serverError != null) 'Server: ${reading.serverError}',
    ];
    final row = Row(
      children: [
        if (serverPending) ...[
          const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2)),
          const SizedBox(width: 6),
          Text('Checking with the server…', style: theme.textTheme.bodySmall),
          const SizedBox(width: 8),
        ],
        Expanded(child: Text(parts.join(' · '), style: theme.textTheme.bodySmall)),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        row,
        for (final e in errors) SelectableText(e, style: TextStyle(fontSize: 12, color: Colors.red.shade800)),
        _PhoneText(text: reading.deviceText),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final date = reading.date;

    if (date == null) {
      return Card(
        color: Colors.orange.shade50,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.help_outline, color: Colors.orange),
                title: Text(serverPending ? 'Phone could not read the date' : 'Date not read'),
                subtitle: Text(serverPending
                    ? 'Waiting for the server, or retake closer to the date in good light.'
                    : 'Retake closer to the date, in good light. If that fails, send it for the server or a supervisor to read.'),
              ),
              Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: _status(theme)),
            ],
          ),
        ),
      );
    }

    return Card(
      color: reading.needsAttention ? Colors.orange.shade50 : Colors.green.shade50,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Expiry date', style: theme.textTheme.labelLarge),
            Text(formatDate(date, precision: reading.precision), style: theme.textTheme.headlineMedium),
            Text(date.toString(), style: theme.textTheme.bodySmall),
            const SizedBox(height: 8),
            Text(reading.source == 'Server' ? 'Read by the server' : 'Read by the phone', style: theme.textTheme.bodySmall),
            _status(theme),
            if (reading.disagree)
              Text('The phone read ${formatDate(reading.device.expiryDate!)}: check which matches the carton.',
                  style: TextStyle(color: Colors.orange.shade900)),
            if (reading.derived) const Text("Not printed: calculated from the manufacture date and the item's shelf life"),
            if (reading.needsAttention) ...[
              const SizedBox(height: 8),
              const Row(
                children: [
                  Icon(Icons.warning_amber, color: Colors.orange),
                  SizedBox(width: 8),
                  Expanded(child: Text('Check that this matches the carton, or retake. A supervisor will review it if in doubt.')),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The raw text the phone read from the photo, folded away: shows why a date was or was not found.
class _PhoneText extends StatefulWidget {
  const _PhoneText({required this.text});

  final String text;

  @override
  State<_PhoneText> createState() => _PhoneTextState();
}

class _PhoneTextState extends State<_PhoneText> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          onTap: () => setState(() => _open = !_open),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(_open ? Icons.expand_less : Icons.expand_more, size: 16),
                Text(_open ? 'Hide the text the phone read' : 'Show the text the phone read', style: style),
              ],
            ),
          ),
        ),
        if (_open)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            color: Colors.black.withValues(alpha: 0.04),
            child: SelectableText(
              widget.text.trim().isEmpty ? '(no text found on the photo)' : widget.text,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
      ],
    );
  }
}

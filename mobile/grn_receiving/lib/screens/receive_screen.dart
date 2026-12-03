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
  });

  final String deviceText;
  final ParsedExpiry device;

  /// Null when the server could not be reached in time (offline).
  final ScanResult? server;
  final double minConfidence;

  /// The server's reading wins when it has one; otherwise the phone's.
  Ymd? get date => server?.isRead == true ? server!.expiryDate : device.expiryDate;

  String? get source => server?.isRead == true ? 'Server' : (device.expiryDate != null ? 'Device' : null);

  DatePrecision get precision =>
      server?.isRead == true ? DatePrecision.day : (device.precision ?? DatePrecision.day);

  /// The worker should look again at the carton (or retake the photo) before confirming.
  bool get needsAttention => server?.isRead == true
      ? server!.needsAttention
      : (device.expiryDate == null || device.ambiguousOrder || device.confidence < minConfidence);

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
      _result = null;
    });

    // 1. On the phone: works without a network.
    var text = '';
    try {
      text = await services.textReader.readText(path);
    } catch (_) {
      text = ''; // the server can still read the photo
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

    // 2. On the server, when it answers quickly; otherwise carry on with the phone's reading.
    ScanResult? server;
    final api = services.api();
    try {
      server = await api.uploadScan(
        scanId: scanId,
        imagePath: path,
        supplierId: po.supplierId,
        itemId: line.itemId,
        deviceText: text,
        timeout: const Duration(seconds: 10),
      );
      _uploaded = true;
    } on OfflineException {
      server = null;
    } on ApiException {
      server = null; // the sync will send the photo again and report the error
    } finally {
      api.close();
    }

    if (!mounted) return;
    setState(() {
      _reading = false;
      _result = ExpiryReading(deviceText: text, device: device, server: server, minConfidence: data.minConfidence);
    });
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
                _ReadingCard(reading: _result!),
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
  const _ReadingCard({required this.reading});

  final ExpiryReading reading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final date = reading.date;

    if (date == null) {
      return Card(
        color: Colors.orange.shade50,
        child: const ListTile(
          leading: Icon(Icons.help_outline, color: Colors.orange),
          title: Text('Date not read'),
          subtitle: Text('Retake closer to the date, in good light. If that fails, send it for the server or a supervisor to read.'),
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
            Text(reading.source == 'Server' ? 'Read by the server' : 'Read by the phone (offline)', style: theme.textTheme.bodySmall),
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

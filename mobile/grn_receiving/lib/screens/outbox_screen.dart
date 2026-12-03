import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../data/local_store.dart';
import '../services.dart';
import '../ui/labels.dart';
import 'home_screen.dart';

/// Everything received on this phone and where each receipt stands on the server.
class OutboxScreen extends StatelessWidget {
  const OutboxScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final sync = ServicesScope.of(context).sync;
    return Scaffold(
      appBar: AppBar(title: const Text('Sent receipts')),
      body: Column(
        children: [
          const SyncBanner(),
          Expanded(
            child: ListenableBuilder(
              listenable: sync,
              builder: (context, _) => RefreshIndicator(
                onRefresh: () => sync.syncNow(refreshData: false),
                child: sync.receipts.isEmpty
                    ? ListView(children: const [SizedBox(height: 120), Center(child: Text('No receipts yet'))])
                    : ListView.separated(
                        itemCount: sync.receipts.length,
                        separatorBuilder: (_, _) => const Divider(height: 1),
                        itemBuilder: (context, i) => _ReceiptTile(receipt: sync.receipts[i]),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ReceiptTile extends StatelessWidget {
  const _ReceiptTile({required this.receipt});

  final LocalReceipt receipt;

  @override
  Widget build(BuildContext context) {
    final r = receipt;
    final status = statusOf(r);
    final date = r.finalExpiryDate ?? r.confirmedExpiryDate;
    final photo = File(r.imagePath);
    final reviewIssues = r.issues.where((i) => i.severity == 'Review').toList();

    return ListTile(
      isThreeLine: true,
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: photo.existsSync()
            ? Image.file(photo, width: 56, height: 56, fit: BoxFit.cover, cacheWidth: 112)
            : const SizedBox(width: 56, height: 56, child: Icon(Icons.image_not_supported_outlined)),
      ),
      title: Text('${r.itemName} · ${cartons(r.cartons)}'),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${r.purchaseOrderNumber} · ${date != null ? formatDate(date) : 'Waiting for server reading'}'),
          Text(formatTime(r.createdAt), style: Theme.of(context).textTheme.bodySmall),
          for (final issue in reviewIssues)
            Text('• ${issueLabels[issue.code] ?? issue.code}', style: TextStyle(color: Colors.orange.shade900)),
          if (r.stage == UploadStage.failed && r.lastError != null)
            Text(r.lastError!, style: TextStyle(color: Colors.red.shade800)),
        ],
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(status.icon, color: status.color),
          Text(status.text, style: TextStyle(color: status.color, fontSize: 12)),
        ],
      ),
    );
  }
}

import 'package:material_ui/material_ui.dart';

import '../data/models.dart';
import '../services.dart';
import '../ui/labels.dart';
import 'outbox_screen.dart';
import 'po_screen.dart';
import 'settings_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final sync = ServicesScope.of(context).sync;
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final data = sync.bootstrap;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Purchase orders'),
            actions: [
              IconButton(
                tooltip: 'Sent receipts',
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const OutboxScreen())),
                icon: Badge(
                  isLabelVisible: sync.pendingCount + sync.reviewCount > 0,
                  label: Text('${sync.pendingCount + sync.reviewCount}'),
                  child: const Icon(Icons.inventory_2_outlined),
                ),
              ),
              IconButton(
                tooltip: 'Settings',
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())),
                icon: const Icon(Icons.settings_outlined),
              ),
            ],
          ),
          body: Column(
            children: [
              const SyncBanner(),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: TextField(
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: 'Search by PO number or supplier',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onChanged: (v) => setState(() => _query = v.trim().toUpperCase()),
                ),
              ),
              Expanded(
                child: RefreshIndicator(
                  onRefresh: sync.syncNow,
                  child: data == null ? _empty(sync.syncing) : _list(data),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _empty(bool syncing) => ListView(
        children: [
          const SizedBox(height: 120),
          Center(
            child: syncing
                ? const CircularProgressIndicator()
                : const Text('No data yet.\nPull down to sync with the server.', textAlign: TextAlign.center),
          ),
        ],
      );

  Widget _list(Bootstrap data) {
    final orders = data.purchaseOrders.where((po) {
      if (_query.isEmpty) return true;
      final supplier = data.supplier(po.supplierId);
      return po.number.toUpperCase().contains(_query) || (supplier?.name.toUpperCase().contains(_query) ?? false);
    }).toList();

    if (orders.isEmpty) {
      return ListView(children: const [SizedBox(height: 120), Center(child: Text('No open purchase orders'))]);
    }

    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: orders.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) {
        final po = orders[i];
        final supplier = data.supplier(po.supplierId);
        final remaining = po.lines.fold<int>(0, (s, l) => s + l.remainingCartons);
        return ListTile(
          leading: const Icon(Icons.receipt_long_outlined),
          title: Text(po.number),
          subtitle: Text('${supplier?.name ?? po.supplierId} · ${po.lines.length} ${po.lines.length == 1 ? 'line' : 'lines'}'),
          trailing: Text('${cartons(remaining)} left'),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => PoScreen(purchaseOrderId: po.id))),
        );
      },
    );
  }
}

/// Connection state, last sync and what is still waiting to be sent.
class SyncBanner extends StatelessWidget {
  const SyncBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final sync = ServicesScope.of(context).sync;
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final color = sync.online ? Colors.green.shade50 : Colors.orange.shade50;
        if (sync.accessDenied) {
          return Material(
            color: Colors.red.shade50,
            child: const ListTile(
              dense: true,
              leading: Icon(Icons.key_off_outlined, color: Colors.red),
              title: Text('The server refused the access key. Check it in Settings; work stays saved on the phone.'),
            ),
          );
        }
        final parts = <String>[
          sync.online ? 'Online' : 'Offline: work is saved on the phone and sent later',
          if (sync.pendingCount > 0) '${sync.pendingCount} waiting to send',
          if (sync.lastSyncAt != null) 'Last sync ${formatTime(sync.lastSyncAt!)}',
        ];
        return Material(
          color: color,
          child: ListTile(
            dense: true,
            leading: sync.syncing
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(sync.online ? Icons.cloud_done_outlined : Icons.cloud_off_outlined),
            title: Text(parts.join(' · ')),
            trailing: IconButton(
              tooltip: 'Sync now',
              onPressed: sync.syncing ? null : sync.syncNow,
              icon: const Icon(Icons.sync),
            ),
          ),
        );
      },
    );
  }
}

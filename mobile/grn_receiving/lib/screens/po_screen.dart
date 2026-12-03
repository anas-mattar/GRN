import 'package:material_ui/material_ui.dart';

import '../services.dart';
import '../ui/labels.dart';
import 'home_screen.dart';
import 'receive_screen.dart';

class PoScreen extends StatelessWidget {
  const PoScreen({super.key, required this.purchaseOrderId});

  final String purchaseOrderId;

  @override
  Widget build(BuildContext context) {
    final sync = ServicesScope.of(context).sync;
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final data = sync.bootstrap;
        final po = data?.purchaseOrder(purchaseOrderId);
        if (data == null || po == null) {
          return Scaffold(
            appBar: AppBar(),
            body: const Center(child: Text('This purchase order is no longer open.')),
          );
        }
        final supplier = data.supplier(po.supplierId);
        return Scaffold(
          appBar: AppBar(title: Text(po.number)),
          body: Column(
            children: [
              const SyncBanner(),
              ListTile(
                leading: const Icon(Icons.local_shipping_outlined),
                title: Text(supplier?.name ?? po.supplierId),
                subtitle: supplier != null && !supplier.dateOrderConfigured
                    ? const Text("This supplier's date format isn't set: dates like 03/04 will go to review")
                    : null,
              ),
              const Divider(height: 1),
              Expanded(
                child: ListView.separated(
                  itemCount: po.lines.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, i) {
                    final line = po.lines[i];
                    final remaining = sync.remainingCartons(po, line);
                    return ListTile(
                      enabled: remaining > 0,
                      title: Text(line.itemName),
                      subtitle: Text('${line.itemSku} · ${cartons(line.orderedCartons)} ordered'),
                      trailing: remaining > 0
                          ? Text('$remaining left', style: Theme.of(context).textTheme.titleMedium)
                          : const Icon(Icons.check, color: Colors.green),
                      onTap: remaining > 0
                          ? () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => ReceiveScreen(purchaseOrderId: po.id, lineId: line.lineId),
                              ))
                          : null,
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

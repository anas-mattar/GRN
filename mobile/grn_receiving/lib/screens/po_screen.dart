import 'package:material_ui/material_ui.dart';

import '../services.dart';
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
            body: const Center(child: Text('أمر الشراء لم يعد مفتوحاً')),
          );
        }
        final supplier = data.supplier(po.supplierId);
        return Scaffold(
          appBar: AppBar(title: Text(po.number, textDirection: TextDirection.ltr)),
          body: Column(
            children: [
              const SyncBanner(),
              ListTile(
                leading: const Icon(Icons.local_shipping_outlined),
                title: Text(supplier?.name ?? po.supplierId),
                subtitle: supplier != null && !supplier.dateOrderConfigured
                    ? const Text('صيغة تاريخ هذا المورد غير معرّفة: التواريخ مثل 03/04 ستُراجع')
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
                      subtitle: Text('${line.itemSku} · طُلب ${line.orderedCartons} كرتونة',
                          textDirection: TextDirection.rtl),
                      trailing: remaining > 0
                          ? Text('متبقٍ $remaining', style: Theme.of(context).textTheme.titleMedium)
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

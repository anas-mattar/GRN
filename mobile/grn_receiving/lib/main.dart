import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'data/local_store.dart';
import 'screens/home_screen.dart';
import 'screens/settings_screen.dart';
import 'services.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final services = Services(
    settings: Settings(await SharedPreferences.getInstance()),
    store: await LocalStore.open(),
    textReader: MlKitTextReader(),
  );
  await services.sync.load();
  runApp(GrnApp(services: services));
}

class GrnApp extends StatefulWidget {
  const GrnApp({super.key, required this.services, this.backgroundSync = true});

  final Services services;

  /// Periodic and on-reconnect sync. Off in widget tests.
  final bool backgroundSync;

  @override
  State<GrnApp> createState() => _GrnAppState();
}

class _GrnAppState extends State<GrnApp> {
  Timer? _receiptsTimer;
  Timer? _dataTimer;
  StreamSubscription<List<ConnectivityResult>>? _connectivity;
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    if (!widget.backgroundSync) return;
    final sync = widget.services.sync;
    // Send queued receipts and follow open ones often; refresh purchase orders less often.
    _receiptsTimer = Timer.periodic(const Duration(seconds: 30), (_) => sync.syncNow(refreshData: false));
    _dataTimer = Timer.periodic(const Duration(minutes: 5), (_) => sync.syncNow());
    _connectivity = Connectivity().onConnectivityChanged.listen((results) {
      if (!results.contains(ConnectivityResult.none)) sync.syncNow();
    });
    _lifecycle = AppLifecycleListener(onResume: sync.syncNow);
    if (widget.services.settings.isConfigured) sync.syncNow();
  }

  @override
  void dispose() {
    _receiptsTimer?.cancel();
    _dataTimer?.cancel();
    _connectivity?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ServicesScope(
      services: widget.services,
      child: MaterialApp(
        title: 'استلام البضائع',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(colorSchemeSeed: const Color(0xFF1F6F5C), useMaterial3: true),
        builder: (context, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
        home: widget.services.settings.isConfigured ? const HomeScreen() : const SettingsScreen(firstRun: true),
      ),
    );
  }
}

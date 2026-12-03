import 'package:material_ui/material_ui.dart';

import '../data/api_client.dart';
import '../services.dart';
import 'home_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, this.firstRun = false});

  final bool firstRun;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _server;
  late final TextEditingController _worker;
  bool _testing = false;
  String? _testResult;
  bool _testOk = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settings = ServicesScope.of(context).settings;
    _server = TextEditingController(text: settings.serverUrl);
    _worker = TextEditingController(text: settings.workerName);
  }

  @override
  void dispose() {
    _server.dispose();
    _worker.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final api = ApiClient(_server.text.trim());
    try {
      await api.getBootstrapJson();
      _testOk = true;
      _testResult = 'تم الاتصال بالخادم بنجاح';
    } on OfflineException catch (e) {
      _testOk = false;
      _testResult = 'تعذر الوصول إلى الخادم: ${e.message}';
    } on ApiException catch (e) {
      _testOk = false;
      _testResult = 'الخادم رد بخطأ: $e';
    } finally {
      api.close();
      if (mounted) setState(() => _testing = false);
    }
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    final services = ServicesScope.of(context);
    services.settings
      ..serverUrl = _server.text
      ..workerName = _worker.text;
    services.sync.syncNow();
    if (widget.firstRun) {
      Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => const HomeScreen()));
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('الإعدادات')),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextFormField(
              controller: _server,
              textDirection: TextDirection.ltr,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'عنوان الخادم',
                helperText: 'مثال: http://192.168.1.10:5090',
                border: OutlineInputBorder(),
              ),
              validator: (v) {
                final uri = Uri.tryParse(v?.trim() ?? '');
                return uri == null || !uri.hasScheme || uri.host.isEmpty ? 'أدخل عنواناً كاملاً يبدأ بـ http:// أو https://' : null;
              },
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _worker,
              decoration: const InputDecoration(labelText: 'اسم العامل أو رقمه', border: OutlineInputBorder()),
              validator: (v) => (v?.trim().isEmpty ?? true) ? 'مطلوب لتسجيل من استلم البضاعة' : null,
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _testing ? null : _test,
              icon: _testing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.wifi_find),
              label: const Text('اختبار الاتصال'),
            ),
            if (_testResult != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_testResult!, style: TextStyle(color: _testOk ? Colors.green.shade800 : Colors.red.shade800)),
              ),
            const SizedBox(height: 24),
            FilledButton(onPressed: _save, child: const Text('حفظ')),
          ],
        ),
      ),
    );
  }
}

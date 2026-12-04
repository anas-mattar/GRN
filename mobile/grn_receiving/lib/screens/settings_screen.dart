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
  late final TextEditingController _key;
  bool _showKey = false;
  bool _testing = false;
  String? _testResult;
  bool _testOk = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settings = ServicesScope.of(context).settings;
    _server = TextEditingController(text: settings.serverUrl);
    _worker = TextEditingController(text: settings.workerName);
    _key = TextEditingController(text: settings.accessKey);
  }

  @override
  void dispose() {
    _server.dispose();
    _worker.dispose();
    _key.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final api = ApiClient(_server.text.trim(), accessKey: _key.text.trim());
    try {
      await api.getBootstrapJson();
      _testOk = true;
      _testResult = 'Connected to the server';
    } on OfflineException catch (e) {
      _testOk = false;
      _testResult = "Can't reach the server: ${e.message}";
    } on ApiException catch (e) {
      _testOk = false;
      _testResult = e.isAccessDenied ? 'Connected, but the access key was refused.' : 'The server returned an error: $e';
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
      ..workerName = _worker.text
      ..accessKey = _key.text;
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
      appBar: AppBar(title: const Text('Settings')),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextFormField(
              controller: _server,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Server address',
                helperText: 'For example http://192.168.1.10:5090',
                border: OutlineInputBorder(),
              ),
              validator: (v) {
                final uri = Uri.tryParse(v?.trim() ?? '');
                return uri == null || !uri.hasScheme || uri.host.isEmpty ? 'Enter a full address starting with http:// or https://' : null;
              },
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _worker,
              decoration: const InputDecoration(labelText: 'Your name or staff number', border: OutlineInputBorder()),
              validator: (v) => (v?.trim().isEmpty ?? true) ? 'Needed to record who received the goods' : null,
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _key,
              obscureText: !_showKey,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: 'Access key',
                helperText: 'From your administrator. Leave empty only on a test server.',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: _showKey ? 'Hide key' : 'Show key',
                  onPressed: () => setState(() => _showKey = !_showKey),
                  icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility),
                ),
              ),
            ),
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: _testing ? null : _test,
              icon: _testing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.wifi_find),
              label: const Text('Test connection'),
            ),
            if (_testResult != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_testResult!, style: TextStyle(color: _testOk ? Colors.green.shade800 : Colors.red.shade800)),
              ),
            const SizedBox(height: 24),
            FilledButton(onPressed: _save, child: const Text('Save')),
          ],
        ),
      ),
    );
  }
}

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'data/api_client.dart';
import 'data/local_store.dart';
import 'sync/sync_service.dart';

/// Reads the text printed on a photo, on the phone, without a network.
abstract class TextReader {
  Future<String> readText(String imagePath);
}

/// Google ML Kit (Latin script: digits, English and Malay labels; Arabic text is left to the server).
class MlKitTextReader implements TextReader {
  final _recognizer = TextRecognizer(script: TextRecognitionScript.latin);

  @override
  Future<String> readText(String imagePath) async =>
      (await _recognizer.processImage(InputImage.fromFilePath(imagePath))).text;
}

class Settings {
  Settings(this._prefs);

  final SharedPreferences _prefs;

  static const defaultServerUrl = 'http://192.168.1.10:5090';

  String get serverUrl => _prefs.getString('serverUrl') ?? defaultServerUrl;
  set serverUrl(String v) => _prefs.setString('serverUrl', v.trim());

  String get workerName => _prefs.getString('workerName') ?? '';
  set workerName(String v) => _prefs.setString('workerName', v.trim());

  /// The device access key given by the administrator (empty when the server has no keys).
  String get accessKey => _prefs.getString('accessKey') ?? '';
  set accessKey(String v) => _prefs.setString('accessKey', v.trim());

  bool get isConfigured => _prefs.containsKey('serverUrl') && workerName.isNotEmpty;
}

/// Everything the screens need, created once at start-up.
class Services {
  Services({required this.settings, required this.store, required this.textReader}) {
    sync = SyncService(store: store, api: api);
  }

  final Settings settings;
  final LocalStore store;
  final TextReader textReader;
  late final SyncService sync;

  /// A client for the current server address (it can change in settings).
  ApiClient api() => ApiClient(settings.serverUrl, accessKey: settings.accessKey);
}

class ServicesScope extends InheritedWidget {
  const ServicesScope({super.key, required this.services, required super.child});

  final Services services;

  static Services of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ServicesScope>()!.services;

  @override
  bool updateShouldNotify(ServicesScope oldWidget) => services != oldWidget.services;
}

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

class CredentialStorage {
  static const _storage = FlutterSecureStorage();

  static Future<void> saveCredentials(String deviceType, String username, String password) async {
    await _storage.write(key: '${deviceType}_username', value: username);
    await _storage.write(key: '${deviceType}_password', value: password);
  }

  static Future<Map<String, String>?> getCredentials(String deviceType) async {
    final user = await _storage.read(key: '${deviceType}_username');
    final pass = await _storage.read(key: '${deviceType}_password');
    if (user != null && pass != null && user.isNotEmpty && pass.isNotEmpty) {
      return {'username': user, 'password': pass};
    }
    return null;
  }

  static Future<void> initializeDefaultCredentials() async {
    if (await getCredentials('ap') == null) {
      await saveCredentials('ap', 'admin', 'Ujl@p@023');
    }
    if (await getCredentials('cam') == null) {
      await saveCredentials('cam', 'Administrator', 'Asdf123');
    }
  }
}
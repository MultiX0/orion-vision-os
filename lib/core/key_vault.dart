import 'package:flutter/services.dart';

/// Where the wearer's API keys are kept. On the phone it is the Android
/// Keystore (SecureStore.kt): a key is encrypted on the device, stays on the
/// device and is never written to a file the app can be asked for, never
/// shown again and never printed. A key goes out only inside a request to
/// the service it belongs to.
abstract class KeyVault {
  /// The key stored under [name], or null.
  Future<String?> read(String name);

  /// Stores [value] under [name]; an empty value removes it.
  Future<void> write(String name, String value);

  Future<void> delete(String name);

  /// The Fish Audio key (speech to text and Orion's voice).
  static const String fish = 'fish_audio';

  /// The key of a language model provider, by the provider's id.
  static String llm(String providerId) => 'llm_$providerId';
}

/// The phone's vault, over the "orion/secure" channel. Values read once are
/// kept in memory for the run, so a request does not wait for the Keystore.
class AndroidKeyVault implements KeyVault {
  static const MethodChannel _channel = MethodChannel('orion/secure');

  final Map<String, String?> _cache = <String, String?>{};

  @override
  Future<String?> read(String name) async {
    if (_cache.containsKey(name)) return _cache[name];
    try {
      final v = await _channel.invokeMethod<String>('read', <String, Object?>{'name': name});
      return _cache[name] = (v == null || v.isEmpty) ? null : v;
    } on MissingPluginException {
      // Not on the phone (a test, a desktop run): there is no vault.
      return null;
    } on PlatformException {
      // The Keystore refused for now: not cached, so the next read asks again.
      return null;
    }
  }

  @override
  Future<void> write(String name, String value) async {
    final v = value.trim();
    await _channel.invokeMethod<void>('write', <String, Object?>{'name': name, 'value': v});
    _cache[name] = v.isEmpty ? null : v;
  }

  @override
  Future<void> delete(String name) async {
    await _channel.invokeMethod<void>('delete', <String, Object?>{'name': name});
    _cache[name] = null;
  }
}

/// A vault in memory, for tests and for a run without the phone.
class MemoryKeyVault implements KeyVault {
  MemoryKeyVault([Map<String, String>? initial]) : _values = <String, String>{...?initial};

  final Map<String, String> _values;

  @override
  Future<String?> read(String name) async => _values[name];

  @override
  Future<void> write(String name, String value) async {
    final v = value.trim();
    if (v.isEmpty) {
      _values.remove(name);
    } else {
      _values[name] = v;
    }
  }

  @override
  Future<void> delete(String name) async => _values.remove(name);
}

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:orion_assistant/orion_assistant.dart';

import '../core/key_vault.dart';
import '../core/settings.dart';

/// The wearer's keys and choice of language model: the Fish Audio key
/// (Orion's ears and voice) and one provider with its key and model
/// (Orion's thinking). The keys are in the phone's Keystore ([KeyVault]);
/// the provider's id, the model's name and a custom address are in
/// settings.json. A key is sent to its own service and nowhere else.
///
/// The first-start setup and Settings both write here; the assistant and the
/// voice read their keys here as they make each request, so a
/// change takes effect at once.
class AssistantAccess extends ChangeNotifier {
  AssistantAccess({required this.vault, required this.settings, http.Client Function()? httpClient}) : _http = httpClient ?? http.Client.new {
    llm = SwitchingLlmClient(_clientOf(provider, baseUrl: settings.assistantBaseUrl));
  }

  final KeyVault vault;
  final ShellSettings settings;
  final http.Client Function() _http;

  /// The client of the provider in use. It stays the same object when the
  /// provider changes.
  late final SwitchingLlmClient llm;

  LlmProvider get provider => LlmProvider.byId(settings.assistantProvider);

  /// The model in use, or the provider's default when none was picked.
  String get model => settings.assistantModel.trim().isEmpty ? provider.defaultModel : settings.assistantModel.trim();

  Future<String?> fishKey() => vault.read(KeyVault.fish);

  Future<String?> llmKey() => vault.read(KeyVault.llm(provider.id));

  /// The key stored for [p], to tell the wearer whether one is there.
  Future<bool> hasLlmKey(LlmProvider p) async => ((await vault.read(KeyVault.llm(p.id))) ?? '').isNotEmpty;

  Future<bool> hasFishKey() async => ((await fishKey()) ?? '').isNotEmpty;

  /// The setup was finished or skipped. Both keys are optional: without the
  /// Fish Audio key Orion uses the phone's own speech recognition and voice,
  /// and without a model key the headset still runs, only the assistant
  /// waits for a key.
  Future<bool> ready() async => settings.setupDone;

  LlmClient _clientOf(LlmProvider p, {String? baseUrl}) =>
      p.client(keyProvider: () => vault.read(KeyVault.llm(p.id)), baseUrl: baseUrl, httpClient: _http());

  /// A client for [p] that uses [key] as typed, not yet stored: for the
  /// model list and the key check.
  LlmClient trial(LlmProvider p, String key, {String? baseUrl}) => p.client(keyProvider: () async => key.trim(), baseUrl: baseUrl, httpClient: _http());

  /// An HTTP client for the Fish Audio key check.
  http.Client newHttpClient() => _http();

  Future<void> saveFishKey(String key) async {
    await vault.write(KeyVault.fish, key);
    notifyListeners();
  }

  /// Stores the choice of provider and model, and the key when one was
  /// typed (an empty [key] keeps the stored one).
  Future<void> saveLlm({required LlmProvider provider, required String model, String key = '', String baseUrl = ''}) async {
    if (key.trim().isNotEmpty) await vault.write(KeyVault.llm(provider.id), key);
    settings
      ..assistantProvider = provider.id
      ..assistantModel = model.trim()
      ..assistantBaseUrl = provider.isCustom ? LlmProvider.cleanBaseUrl(baseUrl) : '';
    await settings.save();
    llm.use(_clientOf(provider, baseUrl: settings.assistantBaseUrl));
    notifyListeners();
  }

  /// The first-start setup is finished.
  Future<void> finishSetup() async {
    settings.setupDone = true;
    await settings.save();
    notifyListeners();
  }
}

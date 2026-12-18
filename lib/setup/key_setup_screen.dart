import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:orion_assistant/orion_assistant.dart';
import 'package:orion_glass/orion_glass.dart';

import '../app/assistant_access.dart';
import '../core/key_vault.dart';
import '../shell/brand.dart';

/// Where the setup screen was opened from.
enum SetupMode {
  /// The first start: both keys are needed before the headset view.
  first,

  /// Settings: the same choices, each one kept unless it is changed.
  edit,
}

/// The keys and the language model, on the phone's flat screen (nobody can
/// type a key inside the stereo view). Two steps: the Fish Audio key
/// (Orion's ears and voice), then the provider, its key and the model.
///
/// Each key is proven with one real call before it is kept: Fish Audio's
/// credit balance (free), then the provider's model list (free) and one
/// tiny request to the chosen model (a fraction of a cent), which proves the
/// key, the model and the credit together. Keys go to the phone's Keystore
/// ([AssistantAccess]) and to their own service only; nothing typed here is
/// shown again, printed or sent anywhere else.
class KeySetupScreen extends StatefulWidget {
  const KeySetupScreen({super.key, required this.access, required this.mode, required this.onDone, this.openUrl});

  final AssistantAccess access;
  final SetupMode mode;

  /// Called when the setup is finished (or, in [SetupMode.edit], left).
  final VoidCallback onDone;

  /// Opens a "Get a key" page in the phone's browser.
  final Future<bool> Function(String url)? openUrl;

  /// Where a Fish Audio key is made.
  static const String fishKeyPage = FishAccount.keyPage;

  @override
  State<KeySetupScreen> createState() => _KeySetupScreenState();
}

class _KeySetupScreenState extends State<KeySetupScreen> {
  AssistantAccess get access => widget.access;
  bool get editing => widget.mode == SetupMode.edit;

  int _step = 0;
  bool _busy = false;

  // Step 1: Fish Audio.
  final TextEditingController _fish = TextEditingController();
  bool _fishSaved = false;
  KeyCheck? _fishResult;

  // Step 2: the language model.
  late LlmProvider _provider = access.provider;
  final TextEditingController _key = TextEditingController();
  final TextEditingController _url = TextEditingController();
  final TextEditingController _modelTyped = TextEditingController();
  final TextEditingController _modelFilter = TextEditingController();
  bool _keySaved = false;
  KeyCheck? _llmResult;
  List<String>? _models;
  late String _model = access.model;

  /// The provider, address and model the last check passed with.
  String? _passed;

  static const Color _ok = Color(0xFF7CD992);
  static const Color _warn = Color(0xFFFFC56B);
  static const Color _bad = Color(0xFFFF8080);

  @override
  void initState() {
    super.initState();
    _url.text = access.settings.assistantBaseUrl;
    if (_provider.isCustom) _modelTyped.text = _model;
    unawaited(_loadSaved());
  }

  Future<void> _loadSaved() async {
    final fish = await access.hasFishKey();
    final llm = await access.hasLlmKey(_provider);
    if (!mounted) return;
    setState(() {
      _fishSaved = fish;
      _keySaved = llm;
    });
  }

  @override
  void dispose() {
    _fish.dispose();
    _key.dispose();
    _url.dispose();
    _modelTyped.dispose();
    _modelFilter.dispose();
    super.dispose();
  }

  String get _chosenModel => _provider.isCustom || (_models?.isEmpty ?? false) ? _modelTyped.text.trim() : _model;

  String get _signature => '${_provider.id}|${_provider.isCustom ? LlmProvider.cleanBaseUrl(_url.text) : ''}|$_chosenModel|${_key.text.trim()}';

  bool get _llmPassed => _passed != null && _passed == _signature;

  // Step 1 ------------------------------------------------------------------

  Future<void> _fishNext({bool keepAnyway = false}) async {
    final typed = _fish.text.trim();
    if (typed.isEmpty) {
      if (_fishSaved) {
        setState(() => _step = 1);
        return;
      }
      setState(() => _fishResult = const KeyCheck(KeyState.wrongKey, 'Paste the Fish Audio key first.'));
      return;
    }
    if (!keepAnyway) {
      setState(() {
        _busy = true;
        _fishResult = null;
      });
      final client = access.newHttpClient();
      final r = await FishAccount.check(typed, client: client);
      client.close();
      if (!mounted) return;
      setState(() {
        _busy = false;
        _fishResult = r;
      });
      if (!r.ok) return;
    }
    await access.saveFishKey(typed);
    if (!mounted) return;
    _fish.clear();
    setState(() {
      _fishSaved = true;
      _step = 1;
    });
  }

  // Step 2 ------------------------------------------------------------------

  Future<void> _pickProvider(LlmProvider p) async {
    if (p.id == _provider.id) return;
    final saved = await access.hasLlmKey(p);
    if (!mounted) return;
    setState(() {
      _provider = p;
      _key.clear();
      _keySaved = saved;
      _llmResult = null;
      _models = null;
      _passed = null;
      _model = p.id == access.provider.id ? access.model : p.defaultModel;
      _modelTyped.text = p.isCustom && p.id == access.provider.id ? access.model : '';
      _modelFilter.clear();
    });
  }

  Future<void> _checkLlm() async {
    final p = _provider;
    final typed = _key.text.trim();
    if (typed.isEmpty && !_keySaved) {
      setState(() => _llmResult = KeyCheck(KeyState.wrongKey, 'Paste the ${p.name} key first.'));
      return;
    }
    if (p.isCustom) {
      final problem = LlmProvider.baseUrlProblem(_url.text);
      if (problem != null) {
        setState(() => _llmResult = KeyCheck(KeyState.failed, problem));
        return;
      }
    }
    final key = typed.isNotEmpty ? typed : (await access.vault.read(KeyVault.llm(p.id))) ?? '';
    final signature = _signature;
    setState(() {
      _busy = true;
      _llmResult = null;
    });
    final client = access.trial(p, key, baseUrl: p.isCustom ? _url.text : null);
    try {
      // The model list costs nothing and proves the key at most providers.
      var fetched = const <LlmModel>[];
      var listed = false;
      try {
        fetched = await client.listModels();
        listed = true;
      } on LlmException catch (e) {
        final k = KeyCheck.fromError(e.type);
        if (k.state == KeyState.wrongKey || k.state == KeyState.noNetwork || k.state == KeyState.noCredit) {
          if (mounted) setState(() => _llmResult = k);
          return;
        }
        // No list at this address: the request below decides.
      }
      final ordered = p.order(fetched).map((m) => m.id).toList();
      final options = ordered.isNotEmpty ? ordered : (p.isCustom ? const <String>[] : p.models);
      if (!mounted) return;
      setState(() {
        _models = listed || !p.isCustom ? options : const <String>[];
        if (!p.isCustom && options.isNotEmpty && !options.contains(_model)) {
          _model = options.contains(p.defaultModel) ? p.defaultModel : options.first;
        }
      });
      final model = _chosenModel;
      if (model.isEmpty) {
        setState(() => _llmResult = const KeyCheck(KeyState.noModel, 'Type the model to use.'));
        return;
      }
      // One tiny request: the key, the model and the credit at once.
      final r = await checkLlmKey(client, model);
      if (!mounted) return;
      setState(() {
        _llmResult = r;
        _passed = r.ok ? _signatureFor(signature, model) : null;
      });
    } finally {
      client.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  /// [signature] with the model the check ran with (the list may have
  /// changed the choice).
  String _signatureFor(String signature, String model) {
    final parts = signature.split('|');
    parts[2] = model;
    return parts.join('|');
  }

  Future<void> _finish({bool keepAnyway = false}) async {
    if (!_llmPassed && !keepAnyway) {
      await _checkLlm();
      if (!_llmPassed) return;
    }
    final model = _chosenModel;
    if (model.isEmpty) return;
    await access.saveLlm(provider: _provider, model: model, key: _key.text, baseUrl: _url.text);
    if (!editing) await access.finishSetup();
    if (!mounted) return;
    _key.clear();
    widget.onDone();
  }

  /// No Fish Audio key: the phone's own speech recognition and voice.
  void _skipFish() {
    _fish.clear();
    setState(() {
      _fishResult = null;
      _step = 1;
    });
  }

  /// No language model key for now: the setup ends and the headset starts.
  /// A key typed later in Settings takes effect at once.
  Future<void> _skipLlm() async {
    _key.clear();
    await access.finishSetup();
    if (!mounted) return;
    widget.onDone();
  }

  Future<void> _paste(TextEditingController c) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) return;
    setState(() => c.text = text);
  }

  Future<void> _open(String url) async {
    if (url.isEmpty) return;
    await widget.openUrl?.call(url);
  }

  // The page ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Orion.bg,
      body: GlassApp(
        child: SafeArea(
          child: LayoutBuilder(
            builder: (context, c) {
              final wide = c.maxWidth >= 640;
              final page = SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(wide ? 8 : 20, 20, 20, 24),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 600),
                    child: _step == 0 ? _fishStep(context) : _llmStep(context),
                  ),
                ),
              );
              if (!wide) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Padding(padding: const EdgeInsets.fromLTRB(20, 16, 20, 0), child: _header(context, compact: true)),
                    Expanded(child: page),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  SizedBox(width: 260, child: Padding(padding: const EdgeInsets.fromLTRB(24, 20, 16, 20), child: _header(context))),
                  Expanded(child: page),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context, {bool compact = false}) {
    final theme = GlassTheme.of(context);
    final p = theme.palette;
    final steps = <Widget>[
      _stepLabel(context, 1, 'Voice', 'Fish Audio', _step == 0, _fishSaved),
      _stepLabel(context, 2, 'Thinking', 'Your language model', _step == 1, false),
    ];
    final title = Row(
      children: <Widget>[
        const OrionStar(size: 30),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            editing ? 'Keys and model' : 'Set up Orion',
            style: theme.typography.title2,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (editing)
          GlassButton(label: 'Cancel', height: 36, onPressed: _busy ? null : widget.onDone),
      ],
    );
    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[title, const SizedBox(height: 10), Row(children: <Widget>[for (final s in steps) Expanded(child: s)])],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        title,
        const SizedBox(height: 22),
        ...steps,
        const Spacer(),
        Text(
          'Keys stay on this phone, encrypted. Each key goes only to its own service. Orion keeps no logs.',
          style: theme.typography.caption.copyWith(color: p.textTertiary),
        ),
      ],
    );
  }

  Widget _stepLabel(BuildContext context, int n, String title, String detail, bool current, bool done) {
    final theme = GlassTheme.of(context);
    final p = theme.palette;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: <Widget>[
          Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: current ? p.text : const Color(0x00000000),
              border: Border.all(color: current ? p.text : p.textTertiary, width: 1.5),
            ),
            child: done && !current
                ? GlassIcon(GlassIcons.check, size: 14, color: p.textSecondary)
                : Text('$n', style: theme.typography.footnote.copyWith(color: current ? Orion.bg : p.textSecondary)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: theme.typography.headline.copyWith(color: current ? p.text : p.textSecondary)),
                Text(detail, style: theme.typography.caption, maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _card(BuildContext context, List<Widget> children) {
    final theme = GlassTheme.of(context);
    return GlassSurface(
      shape: GlassShape(theme.radii.card),
      material: GlassMaterial.regular,
      backdrop: GlassBackdropMode.tintOnly,
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }

  Widget _keyRow({required TextEditingController controller, required String placeholder, required String id}) => Row(
        children: <Widget>[
          Expanded(
            child: GlassTextField(
              key: ValueKey<String>(id),
              id: id,
              controller: controller,
              secure: true,
              systemKeyboard: true,
              placeholder: placeholder,
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(width: 8),
          GlassButton(label: 'Paste', onPressed: _busy ? null : () => _paste(controller)),
        ],
      );

  Widget _getKey(BuildContext context, String url, String shown) {
    final theme = GlassTheme.of(context);
    return Row(
      children: <Widget>[
        GlassButton(label: 'Get a key', icon: GlassIcons.globe, height: 38, onPressed: () => _open(url)),
        const SizedBox(width: 10),
        Expanded(child: Text(shown, style: theme.typography.caption, maxLines: 1, overflow: TextOverflow.ellipsis)),
      ],
    );
  }

  Widget _result(BuildContext context, KeyCheck? r) {
    if (_busy) {
      final theme = GlassTheme.of(context);
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Row(
          children: <Widget>[
            const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.5, color: Orion.cyan)),
            const SizedBox(width: 10),
            Text('Checking with the service...', style: theme.typography.footnote),
          ],
        ),
      );
    }
    if (r == null) return const SizedBox.shrink();
    final theme = GlassTheme.of(context);
    final color = r.ok ? _ok : (r.keyMayBeRight ? _warn : _bad);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: GlassIcon(r.ok ? GlassIcons.check : GlassIcons.close, size: 14, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(child: Text(r.message, style: theme.typography.footnote.copyWith(color: color))),
        ],
      ),
    );
  }

  Widget _fishStep(BuildContext context) {
    final theme = GlassTheme.of(context);
    final typed = _fish.text.trim().isNotEmpty;
    final r = _fishResult;
    return _card(context, <Widget>[
      Text('Fish Audio key', style: theme.typography.title2),
      const SizedBox(height: 6),
      Text(
        'Orion hears you and speaks with a Fish Audio voice. Make an API key at Fish Audio, then paste it here. '
        'This is optional: skip it and Orion uses the phone\'s own speech recognition and voice.',
        style: theme.typography.callout.copyWith(color: theme.palette.textSecondary),
      ),
      const SizedBox(height: 14),
      _getKey(context, KeySetupScreen.fishKeyPage, 'fish.audio/?fpr=ipdev'),
      const SizedBox(height: 14),
      _keyRow(
        controller: _fish,
        id: 'setup/fish',
        placeholder: _fishSaved ? 'Saved. Paste a new key to replace it' : 'Paste the Fish Audio key',
      ),
      _result(context, r),
      const SizedBox(height: 16),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: <Widget>[
          GlassButton(
            label: typed || !_fishSaved ? 'Check key' : 'Next',
            style: GlassButtonStyle.prominent,
            onPressed: _busy ? null : _fishNext,
          ),
          if (r != null && r.keyMayBeRight && typed)
            GlassButton(label: 'Keep this key', onPressed: _busy ? null : () => _fishNext(keepAnyway: true)),
          if (!_fishSaved)
            GlassButton(
              key: const ValueKey<String>('setup/skipFish'),
              label: 'Skip',
              style: GlassButtonStyle.plain,
              onPressed: _busy ? null : _skipFish,
            ),
        ],
      ),
    ]);
  }

  Widget _llmStep(BuildContext context) {
    final theme = GlassTheme.of(context);
    final p = theme.palette;
    final provider = _provider;
    final r = _llmResult;
    final models = _models;
    final passed = _llmPassed;
    return _card(context, <Widget>[
      Text('Language model', style: theme.typography.title2),
      const SizedBox(height: 6),
      Text(
        'Orion thinks with the model you choose. Pick a provider and paste its API key. '
        'This is optional too: without it the headset, the windows and the hands all work, and the assistant waits until you add a key in Settings.',
        style: theme.typography.callout.copyWith(color: p.textSecondary),
      ),
      const SizedBox(height: 14),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          for (final option in LlmProvider.all)
            GlassButton(
              key: ValueKey<String>('provider/${option.id}'),
              label: option.name,
              height: 38,
              style: option.id == provider.id ? GlassButtonStyle.prominent : GlassButtonStyle.glass,
              onPressed: _busy ? null : () => _pickProvider(option),
            ),
        ],
      ),
      const SizedBox(height: 16),
      if (provider.isCustom) ...<Widget>[
        Text('Address of the API', style: theme.typography.footnote),
        const SizedBox(height: 6),
        GlassTextField(
          key: const ValueKey<String>('setup/url'),
          id: 'setup/url',
          controller: _url,
          systemKeyboard: true,
          placeholder: 'https://example.com/v1',
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
      ] else ...<Widget>[
        _getKey(context, provider.keyPage, provider.keyPageShown),
        const SizedBox(height: 12),
      ],
      _keyRow(
        controller: _key,
        id: 'setup/key',
        placeholder: _keySaved ? 'Saved. Paste a new key to replace it' : 'Paste the ${provider.name} key${provider.keyHint.isEmpty ? '' : ' (${provider.keyHint})'}',
      ),
      if (provider.isCustom || (models != null && models.isEmpty)) ...<Widget>[
        const SizedBox(height: 12),
        Text('Model', style: theme.typography.footnote),
        const SizedBox(height: 6),
        GlassTextField(
          key: const ValueKey<String>('setup/model'),
          id: 'setup/model',
          controller: _modelTyped,
          systemKeyboard: true,
          placeholder: 'The model id, as the provider names it',
          onChanged: (_) => setState(() {}),
        ),
      ] else if (models != null) ...<Widget>[
        const SizedBox(height: 14),
        Text('Model', style: theme.typography.footnote),
        const SizedBox(height: 6),
        _modelPicker(context, models),
      ],
      _result(context, r),
      const SizedBox(height: 16),
      Wrap(
        spacing: 10,
        runSpacing: 10,
        children: <Widget>[
          GlassButton(
            label: passed ? (editing ? 'Save' : 'Start Orion') : 'Check key',
            style: GlassButtonStyle.prominent,
            onPressed: _busy ? null : (passed ? _finish : _checkLlm),
          ),
          if (r != null && r.keyMayBeRight && !passed && r.state != KeyState.noModel)
            GlassButton(label: 'Keep anyway', onPressed: _busy ? null : () => _finish(keepAnyway: true)),
          if (!editing)
            GlassButton(
              key: const ValueKey<String>('setup/skipLlm'),
              label: 'Skip',
              style: GlassButtonStyle.plain,
              onPressed: _busy ? null : _skipLlm,
            ),
          GlassButton(label: 'Back', style: GlassButtonStyle.plain, onPressed: _busy ? null : () => setState(() => _step = 0)),
        ],
      ),
    ]);
  }

  Widget _modelPicker(BuildContext context, List<String> models) {
    final theme = GlassTheme.of(context);
    final p = theme.palette;
    final filter = _modelFilter.text.trim().toLowerCase();
    final shown = filter.isEmpty ? models : models.where((m) => m.toLowerCase().contains(filter)).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (models.length > 12) ...<Widget>[
          GlassTextField(
            key: const ValueKey<String>('setup/filter'),
            id: 'setup/filter',
            controller: _modelFilter,
            systemKeyboard: true,
            leadingIcon: GlassIcons.search,
            placeholder: 'Find a model',
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 8),
        ],
        GlassSurface(
          shape: GlassShape(theme.radii.card),
          material: GlassMaterial.thick,
          backdrop: GlassBackdropMode.tintOnly,
          child: SizedBox(
            height: shown.length > 4 ? 200 : 50.0 * shown.length + 8,
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: shown.length,
              itemBuilder: (context, i) {
                final id = shown[i];
                final selected = id == _model;
                return GestureDetector(
                  key: ValueKey<String>('model/$id'),
                  behavior: HitTestBehavior.opaque,
                  onTap: _busy
                      ? null
                      : () => setState(() {
                            _model = id;
                            _llmResult = null;
                          }),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            id == _provider.defaultModel ? '$id (suggested)' : id,
                            style: theme.typography.body.copyWith(color: selected ? p.text : p.textSecondary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (selected) GlassIcon(GlassIcons.check, size: 16, color: p.text),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

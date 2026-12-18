import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:orion_glass/orion_glass.dart';
import 'package:orion_vision/app/assistant_access.dart';
import 'package:orion_vision/core/key_vault.dart';
import 'package:orion_vision/core/settings.dart';
import 'package:orion_vision/setup/key_setup_screen.dart';
import 'package:orion_vision/setup/setup_gate.dart';
import 'package:orion_vision/shell/settings_panel.dart';

/// The first-start setup and the same choices from Settings, on the phone's
/// flat screen, against stand-ins for Fish Audio, Claude and OpenAI that
/// answer as the real services document: a wrong key is refused, a right
/// one is listed and answers.
const String rightFish = 'fish-right-key';
const String rightClaude = 'sk-ant-right-key';
const String rightOpenAi = 'sk-right-openai-key';

/// What the stand-in services saw, without any key.
final List<String> calls = <String>[];

/// When true, nothing answers (no network).
bool offline = false;

String _sse(List<(String?, Map<String, Object?>)> events) =>
    events.map((e) => '${e.$1 == null ? '' : 'event: ${e.$1}\n'}data: ${jsonEncode(e.$2)}\n\n').join();

http.StreamedResponse _json(int status, Object body) =>
    http.StreamedResponse(Stream<List<int>>.value(utf8.encode(jsonEncode(body))), status, headers: <String, String>{'content-type': 'application/json'});

http.StreamedResponse _stream(String body) => http.StreamedResponse(Stream<List<int>>.value(utf8.encode(body)), 200);

Future<http.StreamedResponse> _service(http.BaseRequest req, http.ByteStream body) async {
  await body.drain<void>();
  if (offline) throw const SocketException('no network');
  final u = req.url;
  calls.add('${req.method} ${u.host}${u.path}');
  final bearer = req.headers['authorization'] ?? req.headers['Authorization'];
  switch ('${u.host}${u.path}') {
    case 'api.fish.audio/wallet/self/api-credit':
      return bearer == 'Bearer $rightFish'
          ? _json(200, <String, Object?>{'_id': 'x', 'credit': '4.20', 'has_free_credit': false})
          : _json(401, <String, Object?>{'status': 401, 'message': 'Unauthorized'});
    case 'api.anthropic.com/v1/models':
      if (req.headers['x-api-key'] != rightClaude) {
        return _json(401, <String, Object?>{'type': 'error', 'error': <String, Object?>{'type': 'authentication_error', 'message': 'invalid x-api-key'}});
      }
      return _json(200, <String, Object?>{
        'data': <Object?>[
          <String, Object?>{'type': 'model', 'id': 'claude-haiku-5-5', 'display_name': 'Claude Haiku 5.5'},
          <String, Object?>{'type': 'model', 'id': 'claude-sonnet-5-5', 'display_name': 'Claude Sonnet 5.5'},
        ],
        'has_more': false,
      });
    case 'api.anthropic.com/v1/messages':
      if (req.headers['x-api-key'] != rightClaude) {
        return _json(401, <String, Object?>{'type': 'error', 'error': <String, Object?>{'type': 'authentication_error', 'message': 'invalid x-api-key'}});
      }
      return _stream(_sse(<(String?, Map<String, Object?>)>[
        ('message_start', <String, Object?>{'type': 'message_start', 'message': <String, Object?>{'id': 'm', 'model': 'claude-sonnet-5-5', 'usage': <String, Object?>{}}}),
        ('content_block_start', <String, Object?>{'type': 'content_block_start', 'index': 0, 'content_block': <String, Object?>{'type': 'text', 'text': ''}}),
        ('content_block_delta', <String, Object?>{'type': 'content_block_delta', 'index': 0, 'delta': <String, Object?>{'type': 'text_delta', 'text': 'OK'}}),
        ('content_block_stop', <String, Object?>{'type': 'content_block_stop', 'index': 0}),
        ('message_delta', <String, Object?>{'type': 'message_delta', 'delta': <String, Object?>{'stop_reason': 'end_turn'}, 'usage': <String, Object?>{'output_tokens': 1}}),
        ('message_stop', <String, Object?>{'type': 'message_stop'}),
      ]));
    case 'api.openai.com/v1/models':
      if (bearer != 'Bearer $rightOpenAi') {
        return _json(401, <String, Object?>{'error': <String, Object?>{'message': 'Incorrect API key provided', 'type': 'invalid_request_error', 'code': 'invalid_api_key'}});
      }
      return _json(200, <String, Object?>{
        'object': 'list',
        'data': <Object?>[
          <String, Object?>{'id': 'gpt-6-luna', 'object': 'model'},
          <String, Object?>{'id': 'gpt-6.1-terra', 'object': 'model'},
          <String, Object?>{'id': 'gpt-realtime-2', 'object': 'model'},
        ],
      });
    case 'api.openai.com/v1/responses':
      final item = <String, Object?>{
        'type': 'message',
        'id': 'msg_1',
        'role': 'assistant',
        'content': <Object?>[
          <String, Object?>{'type': 'output_text', 'text': 'OK'},
        ],
      };
      return _stream(_sse(<(String?, Map<String, Object?>)>[
        ('response.created', <String, Object?>{'type': 'response.created', 'response': <String, Object?>{'id': 'r', 'model': 'gpt-6.1-terra'}}),
        ('response.output_text.delta', <String, Object?>{'type': 'response.output_text.delta', 'output_index': 0, 'delta': 'OK'}),
        ('response.output_item.done', <String, Object?>{'type': 'response.output_item.done', 'output_index': 0, 'item': item}),
        ('response.completed', <String, Object?>{
          'type': 'response.completed',
          'response': <String, Object?>{
            'id': 'r',
            'status': 'completed',
            'output': <Object?>[item],
            'usage': <String, Object?>{'input_tokens': 10, 'output_tokens': 1},
          },
        }),
      ]));
  }
  return _json(404, <String, Object?>{'error': 'not found'});
}

/// The kit's fonts, as the Settings goldens load them.
Future<void> _loadFonts() async {
  Future<void> load(String family, List<String> files) async {
    final loader = FontLoader('packages/orion_glass/$family');
    for (final f in files) {
      loader.addFont(Future<ByteData>.value(ByteData.view(File('packages/orion_glass/fonts/$f').readAsBytesSync().buffer)));
    }
    await loader.load();
  }

  await load('Inter', <String>['Inter-Variable.ttf']);
}

void main() {
  late Directory tmp;
  late ShellSettings settings;
  late MemoryKeyVault vault;
  late AssistantAccess access;
  late List<String> opened;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('orion_setup');
    settings = ShellSettings(tmp);
    vault = MemoryKeyVault();
    access = AssistantAccess(vault: vault, settings: settings, httpClient: () => MockClient.streaming(_service));
    opened = <String>[];
    calls.clear();
    offline = false;
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  // A phone in landscape: 2400 x 1080 px at 3x.
  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(2400, 1080);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
  }

  Finder field(String id) => find.descendant(of: find.byKey(ValueKey<String>(id)), matching: find.byType(EditableText));

  Future<void> tap(WidgetTester tester, String label) async {
    final f = find.text(label);
    await tester.ensureVisible(f);
    await tester.pumpAndSettle();
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  /// A button whose work goes to the network: pressed on the real clock,
  /// where the stand-in services answer (a widget test's fake clock never
  /// lets a streamed reply's stall guard finish).
  Future<void> press(WidgetTester tester, String label) async {
    final finder = find.widgetWithText(GlassButton, label);
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    final button = tester.widget<GlassButton>(finder);
    expect(button.onPressed, isNotNull, reason: '$label is enabled');
    await tester.runAsync(() async {
      button.onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String id, String text) async {
    await tester.ensureVisible(field(id));
    await tester.enterText(field(id), text);
    await tester.pumpAndSettle();
  }

  Widget firstStart({VoidCallback? onDone}) => MaterialApp(
        home: KeySetupScreen(
          access: access,
          mode: SetupMode.first,
          onDone: onDone ?? () {},
          openUrl: (url) async {
            opened.add(url);
            return true;
          },
        ),
      );

  testWidgets('empty: nothing is checked or kept, the screen asks for the key', (tester) async {
    phone(tester);
    await tester.pumpWidget(firstStart());
    await tester.pumpAndSettle();
    expect(find.text('Set up Orion'), findsOneWidget);
    expect(find.text('Fish Audio key'), findsOneWidget);
    await press(tester, 'Check key');
    expect(find.text('Paste the Fish Audio key first.'), findsOneWidget);
    expect(calls, isEmpty, reason: 'no request without a key');
    expect(await vault.read(KeyVault.fish), isNull);
    // Where a key is made: the link opens in the phone's browser.
    await tap(tester, 'Get a key');
    expect(opened, <String>['https://fish.audio/?fpr=ipdev']);
  });

  testWidgets('wrong key: Fish Audio refuses it, it is not kept, the setup stays', (tester) async {
    phone(tester);
    await tester.pumpWidget(firstStart());
    await tester.pumpAndSettle();
    await type(tester, 'setup/fish', 'fish-wrong-key');
    await press(tester, 'Check key');
    expect(find.text('This key was rejected. Check that it is copied in full.'), findsOneWidget);
    expect(find.text('Keep this key'), findsNothing, reason: 'a refused key cannot be kept');
    expect(await vault.read(KeyVault.fish), isNull);
    expect(find.text('Fish Audio key'), findsOneWidget);
    expect(calls, <String>['GET api.fish.audio/wallet/self/api-credit']);
  });

  testWidgets('no network: the key cannot be checked, it may be kept anyway', (tester) async {
    phone(tester);
    await tester.pumpWidget(firstStart());
    await tester.pumpAndSettle();
    offline = true;
    await type(tester, 'setup/fish', rightFish);
    await press(tester, 'Check key');
    expect(find.text('No connection. Check the internet and try again.'), findsOneWidget);
    await press(tester, 'Keep this key');
    expect(await vault.read(KeyVault.fish), rightFish);
    expect(find.text('Language model'), findsOneWidget);
  });

  testWidgets('right keys: Fish Audio, then Claude with its model list, then the headset', (tester) async {
    phone(tester);
    var done = 0;
    await tester.pumpWidget(firstStart(onDone: () => done++));
    await tester.pumpAndSettle();

    await type(tester, 'setup/fish', rightFish);
    await press(tester, 'Check key');
    expect(await vault.read(KeyVault.fish), rightFish);
    expect(find.text('Language model'), findsOneWidget);

    // Claude is the first choice; a wrong key is refused on the free model list.
    await type(tester, 'setup/key', 'sk-ant-wrong');
    await press(tester, 'Check key');
    expect(find.text('This key was rejected. Check that it is copied in full.'), findsOneWidget);
    expect(await vault.read(KeyVault.llm('anthropic')), isNull);

    // The right key: the provider's list (the suggested model first), one tiny request, then start.
    await type(tester, 'setup/key', rightClaude);
    await press(tester, 'Check key');
    expect(find.text('The key works.'), findsOneWidget);
    expect(find.text('claude-sonnet-5-5 (suggested)'), findsOneWidget);
    expect(find.text('claude-haiku-5-5'), findsOneWidget);
    expect(calls.where((c) => c == 'POST api.anthropic.com/v1/messages'), hasLength(1));
    await press(tester, 'Start Orion');

    expect(done, 1);
    expect(await vault.read(KeyVault.llm('anthropic')), rightClaude);
    expect(settings.assistantProvider, 'anthropic');
    expect(settings.assistantModel, 'claude-sonnet-5-5');
    expect(settings.setupDone, isTrue);
    expect(await access.ready(), isTrue);
    // The keys are in the vault only: never in the settings file.
    final saved = settings.file.readAsStringSync();
    expect(saved, isNot(contains(rightClaude)));
    expect(saved, isNot(contains(rightFish)));
  });

  testWidgets('no keys: both steps can be skipped and the headset still starts', (tester) async {
    phone(tester);
    var done = 0;
    await tester.pumpWidget(firstStart(onDone: () => done++));
    await tester.pumpAndSettle();

    await press(tester, 'Skip');
    expect(find.text('Language model'), findsOneWidget);
    await press(tester, 'Skip');

    expect(done, 1);
    expect(settings.setupDone, isTrue);
    expect(await access.ready(), isTrue, reason: 'the keys are optional');
    expect(await vault.read(KeyVault.fish), isNull);
    expect(await vault.read(KeyVault.llm('anthropic')), isNull);
    expect(calls, isEmpty, reason: 'nothing is sent without a key');
  });

  testWidgets('the gate: the setup first, the headset after; Settings opens it again to change the provider', (tester) async {
    phone(tester);
    final editing = ValueNotifier<bool>(false);
    await tester.pumpWidget(MaterialApp(
      home: SetupGate(
        access: access,
        editing: editing,
        shell: (_) => Scaffold(
          body: SettingsPanel(settings: settings, access: access, onEditKeys: () => editing.value = true),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Set up Orion'), findsOneWidget, reason: 'no keys yet: the setup comes first');

    await type(tester, 'setup/fish', rightFish);
    await press(tester, 'Check key');
    await type(tester, 'setup/key', rightClaude);
    await press(tester, 'Check key');
    await press(tester, 'Start Orion');
    expect(find.text('Set up Orion'), findsNothing);
    expect(find.text('Claude (Anthropic), claude-sonnet-5-5'), findsOneWidget, reason: 'Settings shows the choice');

    // Later, in Settings: Change opens the same setup over the headset view.
    await tap(tester, 'Change');
    expect(editing.value, isTrue);
    expect(find.text('Keys and model'), findsWidgets);
    // The Fish key is kept: Next goes on without a new one.
    await tap(tester, 'Next');
    await tap(tester, 'ChatGPT (OpenAI)');
    await type(tester, 'setup/key', rightOpenAi);
    await press(tester, 'Check key');
    expect(find.text('gpt-6.1-terra (suggested)'), findsOneWidget);
    expect(find.text('gpt-realtime-2'), findsNothing, reason: 'only chat models are offered');
    await press(tester, 'Save');

    expect(editing.value, isFalse);
    expect(settings.assistantProvider, 'openai');
    expect(settings.assistantModel, 'gpt-6.1-terra');
    expect(await vault.read(KeyVault.llm('openai')), rightOpenAi);
    expect(await vault.read(KeyVault.llm('anthropic')), rightClaude, reason: 'the other provider keeps its key');
    expect(await vault.read(KeyVault.fish), rightFish);
    expect(access.provider.id, 'openai');
    expect(find.text('ChatGPT (OpenAI), gpt-6.1-terra'), findsOneWidget);

    // Cancel leaves everything as it was.
    await tap(tester, 'Change');
    await tap(tester, 'Cancel');
    expect(editing.value, isFalse);
    expect(settings.assistantProvider, 'openai');
  });

  testWidgets("the setup screen at a phone's size: both steps (goldens)", (tester) async {
    await tester.runAsync(_loadFonts);
    phone(tester);
    await tester.pumpWidget(firstStart());
    await tester.pumpAndSettle();
    await expectLater(find.byType(KeySetupScreen), matchesGoldenFile('goldens/setup_fish.png'));
    await type(tester, 'setup/fish', rightFish);
    await press(tester, 'Check key');
    await type(tester, 'setup/key', rightClaude);
    await press(tester, 'Check key');
    await tester.drag(find.byType(SingleChildScrollView), const Offset(0, -200));
    await tester.pumpAndSettle();
    await expectLater(find.byType(KeySetupScreen), matchesGoldenFile('goldens/setup_model.png'));
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:orion_assistant/orion_assistant.dart';

/// A stand-in for a language model when a smoke test needs none: serves
/// scripted turns as the server-sent events the Claude API streams, so the
/// whole loop (screenshots, tool calls, results, speech) runs end to end
/// without a key and without the network. A script is a list of turns; each
/// turn is a list of blocks, either {"tool": name, "input": {...}} or
/// {"text": "..."}. The last turn ends the conversation. With no script
/// active, requests go to [real].
class ScriptedClient extends http.BaseClient {
  ScriptedClient(this.real);

  final http.Client real;
  final List<List<Map<String, Object?>>> _turns = [];
  int _ids = 0;

  /// Requests the script has served so far, for the log.
  final List<Map<String, Object?>> requests = [];

  bool get active => _turns.isNotEmpty;

  void load(List<List<Map<String, Object?>>> turns) {
    _turns
      ..clear()
      ..addAll(turns);
  }

  /// Reads assistant_script.json from [dir] if present.
  Future<bool> loadFile(Directory dir) async {
    try {
      final f = File('${dir.path}/assistant_script.json');
      if (!await f.exists()) return false;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      load([
        for (final t in (j['turns'] as List)) [for (final b in (t as List)) (b as Map).cast<String, Object?>()],
      ]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// The built-in demo: open a window, look, scroll, tap, type, say.
  void loadDefault({String app = 'youtube'}) => load([
        [
          {'tool': 'open_app', 'input': {'name': app, 'layout': app == 'youtube' ? 'wide_video' : 'standard', 'query': ''}},
          {'tool': 'say', 'input': {'text': 'Opening $app.'}},
        ],
        [
          {'tool': 'scroll', 'input': {'id': app, 'direction': 'down', 'amount': 1}},
          {'tool': 'say', 'input': {'text': 'Scrolling down.'}},
        ],
        [
          {'tool': 'tap', 'input': {'id': app, 'x': 0.5, 'y': 0.5}},
        ],
        [
          {'tool': 'move_window', 'input': {'id': app, 'to': 'left', 'amount': 0.5}},
          {'tool': 'resize_window', 'input': {'id': app, 'scale': 1.2}},
        ],
        [
          {'text': 'Done. The window is open, scrolled, tapped, moved and enlarged.'},
        ],
      ]);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_turns.isEmpty) return real.send(request);
    if (request is http.Request) {
      try {
        requests.add(jsonDecode(request.body) as Map<String, Object?>);
      } catch (_) {}
    }
    final turn = _turns.removeAt(0);
    final last = _turns.isEmpty;
    final body = _sse(turn, stopReason: last ? 'end_turn' : 'tool_use');
    // A little latency, like the real thing.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    return http.StreamedResponse(Stream<List<int>>.value(utf8.encode(body)), 200, headers: {'content-type': 'text/event-stream'});
  }

  String _sse(List<Map<String, Object?>> blocks, {required String stopReason}) {
    final b = StringBuffer();
    void ev(String type, Map<String, Object?> data) {
      b.write('event: $type\ndata: ${jsonEncode(<String, Object?>{'type': type, ...data})}\n\n');
    }

    ev('message_start', {
      'message': {
        'id': 'msg_scripted_${_ids++}',
        'model': 'scripted',
        'usage': {'input_tokens': 0, 'output_tokens': 0},
      },
    });
    for (var i = 0; i < blocks.length; i++) {
      final blk = blocks[i];
      if (blk.containsKey('text')) {
        ev('content_block_start', {'index': i, 'content_block': {'type': 'text', 'text': ''}});
        ev('content_block_delta', {'index': i, 'delta': {'type': 'text_delta', 'text': blk['text']}});
      } else {
        final id = 'tool_${_ids++}';
        ev('content_block_start', {
          'index': i,
          'content_block': {'type': 'tool_use', 'id': id, 'name': blk['tool'], 'input': <String, Object?>{}},
        });
        ev('content_block_delta', {'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': jsonEncode(blk['input'] ?? {})}});
      }
      ev('content_block_stop', {'index': i});
    }
    ev('message_delta', {'delta': {'stop_reason': stopReason}, 'usage': {'output_tokens': 1}});
    ev('message_stop', {});
    return b.toString();
  }
}

/// The assistant's client: the scripted stand-in while a script is loaded
/// ([ScriptedClient.active]), else the wearer's provider.
class ScriptedOrLive extends LlmClient {
  ScriptedOrLive({required this.scripted, required this.live})
      : _script = AnthropicClient(keyProvider: () async => 'scripted', client: scripted),
        super(keyProvider: live.keyProvider, baseUrl: live.baseUrl, client: live.httpClient);

  final ScriptedClient scripted;
  final LlmClient live;
  final AnthropicClient _script;

  LlmClient get _now => scripted.active ? _script : live;

  @override
  bool get webSearch => _now.webSearch;

  @override
  Stream<ApiEvent> stream(LlmRequest request, {Duration timeout = const Duration(seconds: 90)}) => _now.stream(request, timeout: timeout);

  @override
  Future<List<LlmModel>> listModels({Duration timeout = const Duration(seconds: 20)}) => live.listModels(timeout: timeout);

  @override
  Future<Map<String, Object?>?> warm(LlmRequest request, {Duration timeout = const Duration(seconds: 30)}) =>
      scripted.active ? Future<Map<String, Object?>?>.value() : live.warm(request, timeout: timeout);

  @override
  void close() => live.close();
}

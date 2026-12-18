import 'dart:async';
import 'dart:convert';

import 'package:orion_assistant/orion_assistant.dart';

import '../core/platform/channels.dart';
import '../core/window_manager.dart';
import 'browser_page.dart';

/// The Browser's page as the tools reach it: JavaScript in the window, and
/// the window's own input (taps, scrolls, keys, typed text) through the
/// assistant's port, so what the assistant does is what a hand would do.
class BrowserDriver {
  BrowserDriver({
    required this.wm,
    required this.port,
    Future<String?> Function(String id, String js)? eval,
    Future<String?> Function(String id, String text)? typeText,
    this.typeIntervalMs = 40,
    this.highlightMs = 300,
    Future<void> Function(Duration d)? wait,
  })  : _evalRaw = eval ?? WebChannel.eval,
        _type = typeText ?? WebChannel.type,
        _wait = wait ?? Future<void>.delayed;

  final WindowManager wm;
  final AssistantWindowPort port;
  final Future<String?> Function(String id, String js) _evalRaw;

  /// JavaScript in the page, never waited on for more than 4 s (a page that
  /// does not answer fails the tool, it does not hang the assistant).
  Future<String?> _eval(String id, String js) =>
      _evalRaw(id, js).timeout(const Duration(seconds: 4), onTimeout: () {
        return null;
      }).catchError((Object e) {
        return null;
      });
  final Future<String?> Function(String id, String text) _type;
  final Future<void> Function(Duration d) _wait;

  /// Typing speed: one character every 40 ms (25 a second), the caret
  /// visible in the field as it goes.
  final int typeIntervalMs;

  /// The element is outlined this long before it is acted on.
  final int highlightMs;

  /// Set by "stop": the typing and the waits end at their next step.
  bool cancelled = false;


  /// The agent's answer: evaluateJavascript hands back the JSON string of
  /// the result as a JSON string.
  Future<Object?> agent(String expr) async {
    final raw = await _eval(kBrowserId, browserAgentCall(expr));
    if (raw == null || raw == 'null' || raw.isEmpty) return null;
    Object? v = jsonDecode(raw);
    if (v is String) v = v.isEmpty ? null : jsonDecode(v);
    return v;
  }

  bool get isOpen => wm.byId(kBrowserId) != null;

  /// A page still loading may not find the element yet: two more tries a
  /// second apart.
  Future<Object?> _retry(Future<Object?> Function() f) async {
    for (var i = 0; i < 3 && !cancelled; i++) {
      final v = await f();
      if (v != null) return v;
      if (i < 2) await _wait(const Duration(seconds: 1));
    }
    return null;
  }

  /// Opens the Browser at [url], or takes it there when it is open; waits
  /// up to [timeout] for the page to finish loading.
  Future<void> openAt(String url, {Duration timeout = const Duration(seconds: 8)}) async {
    if (!isOpen) {
      await wm.open(browserSpec(url: url));
    } else {
      wm.focus(kBrowserId);
      await wm.navigate(kBrowserId, url);
    }
    await waitLoaded(timeout: timeout);
  }

  /// Until the page says it is complete (or [timeout]).
  Future<void> waitLoaded({Duration timeout = const Duration(seconds: 8)}) async {
    final end = DateTime.now().add(timeout);
    await _wait(const Duration(milliseconds: 300));
    while (DateTime.now().isBefore(end) && !cancelled) {
      final s = await _eval(kBrowserId, 'document.readyState');
      if ((s ?? '').contains('complete')) return;
      await _wait(const Duration(milliseconds: 250));
    }
  }

  /// "search for X": the search field of the engine's home, X typed into it
  /// a character at a time, then Enter. Google; DuckDuckGo when Google shows
  /// its consent wall.
  Future<String> search(String query) async {
    cancelled = false;
    final w = wm.byId(kBrowserId);
    final url = w?.pageUrl ?? '';
    final onEngine = url.contains('google.') || url.contains('duckduckgo.');
    if (!onEngine) await openAt(kBrowserHome);
    final now = wm.byId(kBrowserId);
    if (isConsentWall(now?.pageUrl, now?.pageTitle)) {
      await openAt('https://duckduckgo.com/');
    }
    final typed = await type(query, target: 'search', submit: true, clear: true);
    return typed.startsWith('typed') ? 'searched for "$query"; call browser_read to see the results' : typed;
  }

  /// Types [text] into [target] (a number from browser_read, the field's
  /// text, "search", or "" for the focused field): outlined first, then one
  /// character at a time, Enter after it when [submit].
  Future<String> type(String text, {String target = '', bool submit = false, bool clear = false}) async {
    cancelled = false;
    if (!isOpen) return 'the Browser is not open; call browser_open first';
    final t = jsonEncode(target);
    final shown = await _retry(() => agent('(function(){var el = O.find($t); if (!el) return null; var r = O.show(el); r.focus = O.focus(el);'
        '${clear ? "if (r.focus === 'ok' && 'value' in el) { el.value = ''; el.dispatchEvent(new Event('input', {bubbles: true})); }" : ''} return r;})()'));
    if (shown is! Map) {
      return 'no field "$target" on the page; call browser_read to see its fields';
    }
    if (shown['secure'] == true || shown['focus'] == 'secure') {
      return 'that is a password or payment field: the wearer types it themselves. Tell them so.';
    }
    await _wait(Duration(milliseconds: highlightMs));
    for (final ch in text.split('')) {
      if (cancelled) return 'stopped after part of the text';
      await _type(kBrowserId, ch);
      await _wait(Duration(milliseconds: typeIntervalMs));
    }
    if (submit && !cancelled) {
      await port.inject(kBrowserId, const KeyInput('enter'));
      await waitLoaded();
    }
    return 'typed ${text.length} characters into "${shown['label'] ?? target}"${submit ? ' and pressed Enter' : ''}';
  }

  /// Clicks [target]: a number from browser_read, or the element's text.
  /// Outlined first, then a real tap at its centre.
  Future<String> click(String target) async {
    cancelled = false;
    if (!isOpen) return 'the Browser is not open; call browser_open first';
    final t = jsonEncode(target);
    final shown = await _retry(() => agent('(function(){var el = O.find($t); return el ? O.show(el) : null;})()'));
    if (shown is! Map) {
      return 'nothing on the page matches "$target"; call browser_read to see what is there';
    }
    await _wait(Duration(milliseconds: highlightMs));
    if (cancelled) return 'stopped';
    final x = (shown['x'] as num).toDouble(), y = (shown['y'] as num).toDouble();
    final r = await port.inject(kBrowserId, TapInput(x, y));
    if (!r.ok) return 'the tap failed: ${r.error}';
    await waitLoaded(timeout: const Duration(seconds: 5));
    return 'clicked the ${shown['kind']} "${shown['label']}"';
  }

  Future<String> scroll(String direction, double amount) async {
    if (!isOpen) return 'the Browser is not open';
    final a = amount.clamp(0.1, 1.0);
    final (dx, dy) = switch (direction) {
      'up' => (0.0, -a),
      'left' => (-a, 0.0),
      'right' => (a, 0.0),
      _ => (0.0, a),
    };
    final r = await port.inject(kBrowserId, ScrollInput(0.5, 0.5, dx, dy));
    return r.ok ? 'scrolled $direction' : 'the scroll failed: ${r.error}';
  }

  Future<String> back() async {
    if (!isOpen) return 'the Browser is not open';
    final r = await port.inject(kBrowserId, const KeyInput('back'));
    await waitLoaded(timeout: const Duration(seconds: 5));
    return r.ok ? 'went back' : 'could not go back: ${r.error}';
  }

  Future<String> forward() async {
    if (!isOpen) return 'the Browser is not open';
    await _eval(kBrowserId, 'history.forward()');
    await waitLoaded(timeout: const Duration(seconds: 5));
    return 'went forward';
  }

  /// The page as text for the model: title, address, the visible text
  /// (trimmed to [maxText] characters, about 1,000 tokens) and the numbered
  /// visible links, buttons and fields. Password fields show as "password
  /// field", never with a value.
  Future<String> read({int maxText = 4000}) async {
    if (!isOpen) return 'the Browser is not open';
    final r = await agent('O.read($maxText)');
    if (r is! Map) return 'the page could not be read yet; try again in a moment';
    final els = (r['elements'] as List? ?? const []).cast<Map>();
    final b = StringBuffer()
      ..writeln('Title: ${r['title']}')
      ..writeln('Address: ${r['url']}');
    if (r['secureFocused'] == true) b.writeln('A password or payment field has the focus: the wearer types it themselves.');
    b
      ..writeln('Visible text${r['truncated'] == true ? ' (first part)' : ''}:')
      ..writeln(r['text'])
      ..writeln('Links, buttons and fields in view (use the number with browser_click or browser_type):');
    for (final e in els) {
      final label = e['secure'] == true ? 'password field' : e['label'];
      b.writeln('[${e['n']}] ${e['kind']}: $label');
    }
    return b.toString().trim();
  }
}

/// When Orion uses the browser tools: appended to the system prompt.
const String browserPromptRules = '''
The Browser. Orion's own browser is a big 16:9 window (window id "browser"); the wearer watches everything you do in it.
- "search for X", "google X": browser_search with X (it types X into the search field so the wearer sees it, then submits). Then browser_read to see the results.
- "open <site>": browser_open with the site's address (or what the user said; a few words become a search).
- "open the second result", "click <text>", "the blue button", "that link": browser_read first if you have not read this page yet, then browser_click with the element's number (or its text). Use the screenshot (look with id "browser") with the numbered list to tell which element he means.
- "type <text> in the <field>": browser_type with the field's number or text.
- "scroll down", "go back", "go forward": browser_scroll, browser_back, browser_forward.
- "read this page", "what does it say about Y": browser_read and answer from its text with say, briefly.
- Several steps: read, act, read again until done, then confirm in a few words with say. Stop when the wearer says stop.
- Never type into a password, card or payment field: tell the wearer to type it themselves.''';

/// The browser tools over [driver].
List<AssistantExtraTool> browserTools(BrowserDriver driver) => <AssistantExtraTool>[
      AssistantExtraTool(
        name: 'browser_open',
        description: 'Open the Browser (or take it) to a site address or, for words that are not an address, to a search for them.',
        properties: const {
          'target': {'type': 'string', 'description': 'A web address (wikipedia.org, https://...) or words to search for.'},
        },
        required: const ['target'],
        promptRules: browserPromptRules,
        run: (i) async {
          final t = '${i['target']}';
          final url = browserTarget(t);
          await driver.openAt(url);
          return 'opened ${driver.wm.byId(kBrowserId)?.pageUrl ?? url}; call browser_read to see the page';
        },
      ),
      AssistantExtraTool(
        name: 'browser_search',
        description: 'Search the web in the Browser: types the words into the search field one character at a time, visibly, then submits.',
        properties: const {
          'query': {'type': 'string', 'description': 'The words to search for.'},
        },
        required: const ['query'],
        reversible: false,
        run: (i) => driver.search('${i['query']}'),
      ),
      AssistantExtraTool(
        name: 'browser_type',
        description: 'Type text into a field of the Browser page, one character at a time, after outlining the field. '
            'Never for passwords or payment fields.',
        properties: const {
          'text': {'type': 'string'},
          'target': {'type': 'string', 'description': 'The field: its number from browser_read, its text, "search", or "" for the focused field.'},
          'submit': {'type': 'boolean', 'description': 'Press Enter after typing.'},
        },
        required: const ['text', 'target', 'submit'],
        reversible: false,
        run: (i) => driver.type('${i['text']}', target: '${i['target']}', submit: i['submit'] == true),
      ),
      AssistantExtraTool(
        name: 'browser_click',
        description: 'Click a link, button or field on the Browser page, after outlining it for a moment.',
        properties: const {
          'target': {'type': 'string', 'description': 'The element\'s number from browser_read, or its text.'},
        },
        required: const ['target'],
        reversible: false,
        run: (i) => driver.click('${i['target']}'),
      ),
      AssistantExtraTool(
        name: 'browser_scroll',
        description: 'Scroll the Browser page.',
        properties: const {
          'direction': {'type': 'string', 'enum': ['up', 'down', 'left', 'right']},
          'amount': {'type': 'number', 'description': 'Fraction of the window, 0.1 to 1.'},
        },
        required: const ['direction', 'amount'],
        run: (i) => driver.scroll('${i['direction']}', (i['amount'] as num).toDouble()),
      ),
      AssistantExtraTool(
        name: 'browser_back',
        description: 'Go back one page in the Browser.',
        run: (_) => driver.back(),
      ),
      AssistantExtraTool(
        name: 'browser_forward',
        description: 'Go forward one page in the Browser.',
        run: (_) => driver.forward(),
      ),
      AssistantExtraTool(
        name: 'browser_read',
        description: 'Read the Browser page: its title, address, visible text (trimmed) and a numbered list of the links, buttons and fields in view.',
        run: (_) => driver.read(),
      ),
    ];

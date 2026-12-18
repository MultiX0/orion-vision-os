import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Shell settings, stored as settings.json in the app's external files dir.
/// No key is in this file: the keys are in the phone's Keystore
/// (lib/core/key_vault.dart).
class ShellSettings extends ChangeNotifier {
  ShellSettings(this.dir);

  final Directory dir;

  /// The language model provider the wearer chose (an id of
  /// `LlmProvider.all`), its model, and the address when the provider is
  /// the custom OpenAI-compatible one.
  String assistantProvider = 'anthropic';
  String assistantModel = 'claude-sonnet-5-5';
  String assistantBaseUrl = '';

  /// The first-start setup (keys, provider, model) was finished.
  bool setupDone = false;

  /// How far behind the sensors the camera image is shown. Windows are
  /// placed with the head pose of that long ago so they move with the room.
  int cameraLatencyMs = 80;

  /// The landmark skeleton over the hands: a debug view, off by default
  /// (it was on by default before 2026-11-18 and showed in the headset and
  /// in every recording). Only a choice saved under [_skeletonKey] counts.
  /// Never drawn while a recording runs (the eyes' layer is the video's).
  bool showHandSkeleton = false;
  static const String _skeletonKey = 'handSkeleton2026_11_18';

  /// The debug HUD (left edge, under the top bar): off, or the short form
  /// (rates, latency, log, heat), or [hudFull] for every line.
  bool showHud = true;
  bool hudFull = false;
  bool shizukuEnabled = false;
  bool stereo = true;
  bool wakeWordEnabled = true;

  /// Horizontal field of view of the passthrough camera, degrees. Sets the
  /// scale at which the room is drawn and so the scale of everything placed
  /// in it.
  double cameraHfovDeg = 75;

  /// Replace [cameraHfovDeg] with the field of view the camera reports for
  /// its lens (CameraModule's intrinsics) when they arrive. Off when the
  /// settings file pins a value.
  bool cameraHfovFromDevice = true;

  /// Draws the passthrough enlarged to fill the eye instead of at its true
  /// angular size with black borders.
  bool fillPassthrough = true;
  String keyboardLanguage = 'en';

  /// System windows drawn once into an image for both eyes (WindowSnapshot);
  /// Settings > Developer. A settings.json from before this key reads as on.
  bool snapshotWindows = true;

  /// Settings > Developer "Fast commands (on device)": simple commands (open,
  /// close, move, resize, recenter, scroll, volume, recording ...) run from the
  /// on-device grammar with no API call.
  bool fastCommands = true;

  /// Settings > Developer "End simple replies in one round".
  bool oneRoundReplies = true;

  /// Tells the listeners a value changed without writing the file.
  void changed() => notifyListeners();

  File get file => File('${dir.path}/settings.json');

  Future<void> load() async {
    try {
      if (await file.exists()) {
        final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        assistantProvider = j['assistantProvider'] as String? ?? assistantProvider;
        assistantModel = j['assistantModel'] as String? ?? assistantModel;
        assistantBaseUrl = j['assistantBaseUrl'] as String? ?? assistantBaseUrl;
        setupDone = j['setupDone'] as bool? ?? setupDone;
        cameraLatencyMs = j['cameraLatencyMs'] as int? ?? cameraLatencyMs;
        showHandSkeleton = j[_skeletonKey] as bool? ?? showHandSkeleton;
        showHud = j['showHud'] as bool? ?? showHud;
        hudFull = j['hudFull'] as bool? ?? hudFull;
        shizukuEnabled = j['shizukuEnabled'] as bool? ?? shizukuEnabled;
        stereo = j['stereo'] as bool? ?? stereo;
        wakeWordEnabled = j['wakeWordEnabled'] as bool? ?? wakeWordEnabled;
        cameraHfovDeg = (j['cameraHfovDeg'] as num?)?.toDouble() ?? cameraHfovDeg;
        cameraHfovFromDevice = j['cameraHfovFromDevice'] as bool? ?? cameraHfovFromDevice;
        fillPassthrough = j['fillPassthrough'] as bool? ?? fillPassthrough;
        keyboardLanguage = j['keyboardLanguage'] as String? ?? keyboardLanguage;
        snapshotWindows = j['snapshotWindows'] as bool? ?? snapshotWindows;
        fastCommands = j['fastCommands'] as bool? ?? fastCommands;
        oneRoundReplies = j['oneRoundReplies'] as bool? ?? oneRoundReplies;
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> save() async {
    final j = {
      'assistantProvider': assistantProvider,
      'assistantModel': assistantModel,
      'assistantBaseUrl': assistantBaseUrl,
      'setupDone': setupDone,
      'cameraLatencyMs': cameraLatencyMs,
      _skeletonKey: showHandSkeleton,
      'showHud': showHud,
      'hudFull': hudFull,
      'shizukuEnabled': shizukuEnabled,
      'stereo': stereo,
      'wakeWordEnabled': wakeWordEnabled,
      'cameraHfovDeg': cameraHfovDeg,
      'cameraHfovFromDevice': cameraHfovFromDevice,
      'fillPassthrough': fillPassthrough,
      'keyboardLanguage': keyboardLanguage,
      'snapshotWindows': snapshotWindows,
      'fastCommands': fastCommands,
      'oneRoundReplies': oneRoundReplies,
    };
    await dir.create(recursive: true);
    await file.writeAsString(const JsonEncoder.withIndent('  ').convert(j));
    notifyListeners();
  }
}

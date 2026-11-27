import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../core/utils/screen_awake.dart';

part 'protected_video_windows.dart';


/// Device support for protected playback.
enum DrmSupport {
  /// Android with hardware Widevine (L1): strict policy playable.
  /// Windows (NOVA PC app): hardware PlayReady SL3000.
  hardware,

  /// Android with software Widevine only (L3): playable only when the
  /// server allows software fallback. Windows: software PlayReady SL2000,
  /// which the server allows for the PC app.
  software,

  /// Android without Widevine.
  none,

  /// iPhone/iPad: FairPlay on AVPlayer (D-118), when the server offers it.
  fairplay,

  /// Anything else (tests, other desktops).
  unsupported,
}

/// The NOVA PC app (owner decision 2026-10-29): the same app built for
/// Windows, PlayReady instead of Widevine.
bool get isWindowsApp => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;

/// PlayReady key systems the PC app's player asks for (EME through
/// WebView2): SL3000 hardware, else SL2000 software.
const String playReadyKeySystem = 'com.microsoft.playready.recommendation';
const String playReadyHardwareKeySystem = 'com.microsoft.playready.recommendation.3000';

/// Temporary build switch (owner request 2026-10-06, D-120):
/// `--dart-define=NOVA_CLEAR_ONLY=true` reports no DRM, so the app asks for
/// the clear copy; FLAG_SECURE, the capture guard and the watermark stay.
/// The server still decides: the clear copy is refused in mode A.
const bool clearOnlyBuild = bool.fromEnvironment('NOVA_CLEAR_ONLY');

Future<DrmSupport> detectDrmSupport() async {
  if (kIsWeb || clearOnlyBuild) return DrmSupport.unsupported;
  switch (defaultTargetPlatform) {
    case TargetPlatform.iOS:
      return DrmSupport.fairplay;
    case TargetPlatform.windows:
      // `SL3000`, `SL2000` or `none`, probed through the player's own CDM
      // (protected_player.cpp), like Android's `widevineLevel`. 2026-11-27:
      // `unknown` (no answer within 25 s) plays PlayReady SL2000, which every
      // Windows 10/11 PC has, instead of asking for the clear copy, whose
      // picture stayed black on PCs with a graphics card; `none` and `error`
      // (the probe's WebView2 failed) still ask for the clear copy.
      final Stopwatch clock = Stopwatch()..start();
      try {
        final String? level =
            await const MethodChannel('nova/drm').invokeMethod<String>('playreadyLevel');
        WindowsProbe._record(level ?? 'none', clock.elapsedMilliseconds);
        return switch (level) {
          'SL3000' => DrmSupport.hardware,
          'SL2000' || 'unknown' => DrmSupport.software,
          _ => DrmSupport.none,
        };
      } on PlatformException {
        WindowsProbe._record('error', clock.elapsedMilliseconds);
        return DrmSupport.none;
      } on MissingPluginException {
        return DrmSupport.unsupported;
      }
    case TargetPlatform.android:
      try {
        final String? level =
            await const MethodChannel('nova/drm').invokeMethod<String>('widevineLevel');
        return switch (level) {
          'L1' => DrmSupport.hardware,
          null => DrmSupport.none,
          _ => DrmSupport.software,
        };
      } on PlatformException {
        return DrmSupport.none;
      } on MissingPluginException {
        return DrmSupport.unsupported;
      }
    default:
      return DrmSupport.unsupported;
  }
}

/// The PC app's last PlayReady probe (2026-11-27), for the playback
/// diagnostics: its answer (`SL3000`, `SL2000`, `none`, `unknown` or
/// `error`) and how long the player waited for it.
class WindowsProbe {
  WindowsProbe._();

  static String? answer;
  static int waitedMs = 0;

  static void _record(String level, int ms) {
    answer = level;
    waitedMs = ms;
  }
}

/// What the PC app's player page drew once a video had played 10 s
/// (2026-11-27): frames presented on the page (none for PlayReady, whose
/// frames go through Media Foundation; none either for a page Chromium takes
/// for hidden), frames decoded and dropped (-1: unknown), and how long the
/// page was hidden.
class PictureCheck {
  const PictureCheck({
    required this.presented,
    required this.decoded,
    required this.dropped,
    required this.hiddenMs,
    required this.playedMs,
    required this.visible,
  });

  factory PictureCheck.fromEvent(Map<dynamic, dynamic> event) {
    int count(String key) => event[key] is num ? (event[key] as num).toInt() : -1;
    return PictureCheck(
      presented: count('presented'),
      decoded: count('decoded'),
      dropped: count('dropped'),
      hiddenMs: count('hiddenMs'),
      playedMs: count('playedMs'),
      visible: event['visible'] == true,
    );
  }

  final int presented;
  final int decoded;
  final int dropped;
  final int hiddenMs;
  final int playedMs;
  final bool visible;

  /// The clear copy draws through the page: no frame presented there is a
  /// black picture with sound.
  bool blackClearPicture({required bool clear}) => clear && presented <= 0;
}

/// Live state of the native player.
class VideoState {
  const VideoState({
    this.phase = 'idle',
    this.playing = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.buffered = Duration.zero,
    this.heights = const <int>[],
    this.firstFrame = false,
    this.liveOffset,
    this.errorCategory,
    this.errorKind,
    this.errorCode = 0,
    this.errorCause = 0,
    this.licenseStatus = 0,
    this.bandwidthBps,
    this.videoHeight,
    this.drmFallbacks = 0,
  });

  /// idle | buffering | ready | ended.
  final String phase;
  final bool playing;
  final Duration position;
  final Duration duration;
  final Duration buffered;

  /// Available video heights (within the server cap), highest first.
  final List<int> heights;

  /// A decoded frame has been shown (web `first_frame`).
  final bool firstFrame;

  /// Distance behind the live edge (Lives only).
  final Duration? liveOffset;

  /// Set when the native player failed (web failure categories).
  final String? errorCategory;

  /// `drm`, `decoder` or `other`: what failed (D-070 fallback reason).
  final String? errorKind;

  /// Native error code (Media3 `PlaybackException.errorCode`, AVFoundation
  /// code on iPhone), telemetry `error_data_code`.
  final int errorCode;

  /// D-195: what Media3 actually threw under [errorCode] (Android; 0 elsewhere or unknown), telemetry
  /// `error_cause` — e.g. 1 a stuck playlist, 2 a reset playlist (see `ProtectedPlayerView.causeCode`).
  final int errorCause;

  /// HTTP status of the last licence exchange, telemetry `license_status`.
  final int licenseStatus;

  /// D-192: the native player's measured bandwidth estimate (Android; null
  /// before any measurement) and the height of the rendition it plays.
  final int? bandwidthBps;
  final int? videoHeight;

  /// PC app (D-212): how many times this player went on in software
  /// PlayReady after hardware showed no picture (the page's `drm` event).
  final int drmFallbacks;

  VideoState copyWith({
    String? phase,
    bool? playing,
    Duration? position,
    Duration? duration,
    Duration? buffered,
    List<int>? heights,
    bool? firstFrame,
    Duration? liveOffset,
    String? errorCategory,
    String? errorKind,
    int? errorCode,
    int? errorCause,
    int? licenseStatus,
    int? bandwidthBps,
    int? videoHeight,
    int? drmFallbacks,
  }) =>
      VideoState(
        phase: phase ?? this.phase,
        playing: playing ?? this.playing,
        position: position ?? this.position,
        duration: duration ?? this.duration,
        buffered: buffered ?? this.buffered,
        heights: heights ?? this.heights,
        firstFrame: firstFrame ?? this.firstFrame,
        liveOffset: liveOffset ?? this.liveOffset,
        errorCategory: errorCategory ?? this.errorCategory,
        errorKind: errorKind ?? this.errorKind,
        errorCode: errorCode ?? this.errorCode,
        errorCause: errorCause ?? this.errorCause,
        licenseStatus: licenseStatus ?? this.licenseStatus,
        bandwidthBps: bandwidthBps ?? this.bandwidthBps,
        videoHeight: videoHeight ?? this.videoHeight,
        drmFallbacks: drmFallbacks ?? this.drmFallbacks,
      );
}

/// Commands and state for one native `ProtectedPlayerView`.
class ProtectedVideoController extends ValueNotifier<VideoState> {
  ProtectedVideoController() : super(const VideoState());

  MethodChannel? _methods;
  StreamSubscription<dynamic>? _events;

  /// Windows: where the video window goes ([_WindowsVideoSurface]).
  Future<void> _setRect(Rect rect, {required bool visible}) async {
    await _methods?.invokeMethod<void>('setRect', <String, Object>{
      'x': rect.left,
      'y': rect.top,
      'width': rect.width,
      'height': rect.height,
      'visible': visible,
    });
  }

  void _attach(int viewId) {
    // A new native view for this controller: the previous one must stop,
    // or its sound goes on behind the new picture (iPhone keeps it alive).
    _events?.cancel();
    _methods?.invokeMethod<void>('release').catchError((Object _) {});
    _methods = MethodChannel('nova/protected_player_$viewId');
    _events = EventChannel('nova/protected_player_$viewId/events')
        .receiveBroadcastStream()
        .listen(_onEvent, onError: (Object _) {
      value = value.copyWith(errorCategory: 'delivery');
    });
    if (_fill) unawaited(setFill(true));
  }

  void _onEvent(dynamic message) {
    // Windows sends the player page's events as JSON text.
    Object? event = message;
    if (event is String) {
      try {
        event = jsonDecode(event);
      } on FormatException {
        return;
      }
    }
    if (event is! Map) return;
    switch (event['event']) {
      case 'state':
        value = value.copyWith(phase: '${event['state']}');
        if (event['state'] == 'ended') ScreenAwake.release(this);
      case 'playing':
        value = value.copyWith(playing: event['value'] == true);
        // D-133: the screen stays on while the picture moves, as on YouTube.
        event['value'] == true ? ScreenAwake.hold(this) : ScreenAwake.release(this);
      case 'position':
        value = value.copyWith(
          position: Duration(milliseconds: (event['position'] as num).toInt()),
          duration: Duration(milliseconds: (event['duration'] as num).toInt()),
          buffered: Duration(milliseconds: (event['buffered'] as num).toInt()),
          liveOffset: event['liveOffset'] is num && (event['liveOffset'] as num) >= 0
              ? Duration(milliseconds: (event['liveOffset'] as num).toInt())
              : null,
          bandwidthBps: event['bandwidth'] is num && (event['bandwidth'] as num) > 0 ? (event['bandwidth'] as num).toInt() : null,
          videoHeight: event['height'] is num && (event['height'] as num) > 0 ? (event['height'] as num).toInt() : null,
        );
      case 'firstFrame':
        value = value.copyWith(firstFrame: true);
      case 'picture':
        onPictureCheck?.call(PictureCheck.fromEvent(event));
      case 'drm':
        if (event['fallback'] == true) value = value.copyWith(drmFallbacks: value.drmFallbacks + 1);
      case 'tracks':
        value = value.copyWith(
          heights: <int>[for (final Object? h in event['heights'] as List) (h as num).toInt()],
        );
      case 'error':
        value = value.copyWith(
          errorCategory: '${event['category']}',
          errorKind: event['kind'] is String ? event['kind'] as String : 'other',
          errorCode: event['code'] is num ? (event['code'] as num).toInt() : 0,
          errorCause: event['cause'] is num ? (event['cause'] as num).toInt() : 0,
          licenseStatus: event['licenseStatus'] is num ? (event['licenseStatus'] as num).toInt() : 0,
          playing: false,
        );
        ScreenAwake.release(this);
    }
  }

  Future<void> _call(String method, [Map<String, Object?>? args]) async {
    await _methods?.invokeMethod<void>(method, args);
  }

  Future<void> play() => _call('play');
  Future<void> pause() => _call('pause');
  Future<void> seekTo(Duration position) =>
      _call('seekTo', <String, Object>{'ms': position.inMilliseconds});
  Future<void> setSpeed(double speed) => _call('setSpeed', <String, Object>{'speed': speed});

  /// 0 = automatic.
  Future<void> setQuality(int height) => _call('setQuality', <String, Object>{'height': height});
  Future<void> setVolume(double volume) => _call('setVolume', <String, Object>{'volume': volume});
  Future<void> seekToLiveEdge() => _call('seekToLiveEdge');

  /// D-190: a Live that fell behind its live window (Android Media3 1002)
  /// starts again at the live edge in the same native player — same media
  /// item, source and DRM session manager, no new authorization. The
  /// failure is cleared first, so the next one is reported again. False
  /// when the native player could not do it (then: a full reload).
  Future<bool> recoverAtLiveEdge() async {
    final VideoState failed = value;
    value = VideoState(
      phase: 'buffering',
      position: failed.position,
      duration: failed.duration,
      buffered: failed.buffered,
      heights: failed.heights,
      firstFrame: failed.firstFrame,
      liveOffset: failed.liveOffset,
      licenseStatus: failed.licenseStatus,
      drmFallbacks: failed.drmFallbacks,
    );
    final MethodChannel? methods = _methods;
    if (methods == null) return false;
    try {
      await methods.invokeMethod<void>('recoverAtLiveEdge');
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// D-192 F (Android): the sound only (video track disabled, no video
  /// segment loaded; the DRM session and the audio key stay) or the picture
  /// again. False when the native player cannot.
  Future<bool> setAudioOnly(bool on) => _optional('setAudioOnly', <String, Object>{'on': on});

  /// D-192 H (Android): the Live's target distance behind the live edge;
  /// null = the MediaItem's own (12 s). False when the native player cannot.
  Future<bool> setLiveTargetOffset(Duration? offset) =>
      _optional('setLiveTargetOffset', <String, Object>{'ms': offset?.inMilliseconds ?? -1});

  Future<bool> _optional(String method, Map<String, Object> args) async {
    final MethodChannel? methods = _methods;
    if (methods == null) return false;
    try {
      await methods.invokeMethod<void>(method, args);
      return true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Owner 2026-11-21: in full screen the picture fills the whole screen
  /// (cropped to its shape, never stretched); false = the whole picture.
  /// False when the native player cannot.
  Future<bool> setFill(bool on) {
    _fill = on;
    return _optional('setFill', <String, Object>{'on': on});
  }

  /// Kept for a native view attached later (a player created in full screen).
  bool _fill = false;

  /// PC app (2026-11-27): told once a video has played 10 s.
  void Function(PictureCheck check)? onPictureCheck;

  /// A renewed Live entitlement for future licence requests.
  Future<void> renewToken(String token) => _call('renewToken', <String, Object>{'token': token});

  /// PC app (D-212): hardware PlayReady shows no picture, go on in software
  /// in this player. The page answers with a `drm` fallback event, and does
  /// nothing on software PlayReady or a clear stream. False elsewhere.
  Future<bool> softwareFallback() => _optional('softwareFallback', const <String, Object>{});

  @override
  void dispose() {
    ScreenAwake.release(this);
    _events?.cancel();
    _call('release');
    super.dispose();
  }
}

/// The native player surface. Android: Media3 on a secure SurfaceView,
/// embedded with hybrid composition (a Widevine L1 decoder can only render
/// to a real SurfaceView), for both DRM and the clear copy. iPhone:
/// AVPlayer, FairPlay HLS (D-118) or the clear copy. Windows: PlayReady
/// DASH or the clear copy in a capture-protected video window behind a
/// transparent hole of this widget ([_WindowsVideoSurface]).
class ProtectedVideoView extends StatelessWidget {
  const ProtectedVideoView({
    super.key,
    required this.manifest,
    required this.controller,
    this.licenseUrl = '',
    this.certificateUrl = '',
    this.token = '',
    this.clear = false,
    this.startSeconds = 0,
    this.maxHeight,
    this.live = false,
    this.keySystem = playReadyKeySystem,
    this.robustness = '2000',
    this.startBps,
    this.audioOnly = false,
  });

  final String manifest;
  final String licenseUrl;

  /// FairPlay application certificate (iPhone only).
  final String certificateUrl;
  final String token;

  /// The D-070 clear HLS copy: no DRM, watermark only.
  final bool clear;
  final int startSeconds;
  final int? maxHeight;
  final bool live;
  final ProtectedVideoController controller;

  /// Windows only: the PlayReady key system and video robustness (`3000`
  /// hardware, `2000` software) the player asks for.
  final String keySystem;
  final String robustness;

  /// D-192 G (Android): the first bandwidth estimate ([AbrStartMemory]).
  final int? startBps;

  /// D-192 F (Android): a fresh player of a Live already in sound only.
  final bool audioOnly;

  static const String viewType = 'nova/protected-player';
  static const String iosViewType = 'nova/clear-player';

  @override
  Widget build(BuildContext context) {
    final Map<String, Object?> params = <String, Object?>{
      'manifest': manifest,
      'clear': clear,
      'license': licenseUrl,
      'certificate': certificateUrl,
      'token': token,
      'startMs': startSeconds * 1000,
      'maxHeight': maxHeight,
      'live': live,
      if (startBps != null) 'startBps': startBps,
      if (audioOnly) 'audioOnly': true,
    };
    if (isWindowsApp) {
      return _WindowsVideoSurface(
        params: <String, Object?>{...params, 'keySystem': keySystem, 'robustness': robustness},
        controller: controller,
      );
    }
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      return UiKitView(
        viewType: iosViewType,
        layoutDirection: TextDirection.ltr,
        creationParams: params,
        creationParamsCodec: const StandardMessageCodec(),
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        onPlatformViewCreated: controller._attach,
      );
    }
    return PlatformViewLink(
      viewType: viewType,
      surfaceFactory: (BuildContext context, PlatformViewController view) =>
          AndroidViewSurface(
        controller: view as AndroidViewController,
        gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      ),
      onCreatePlatformView: (PlatformViewCreationParams create) {
        final AndroidViewController view =
            PlatformViewsService.initExpensiveAndroidView(
          id: create.id,
          viewType: viewType,
          layoutDirection: TextDirection.ltr,
          creationParams: params,
          creationParamsCodec: const StandardMessageCodec(),
          onFocus: () => create.onFocusChanged(true),
        );
        view
          ..addOnPlatformViewCreatedListener(create.onPlatformViewCreated)
          ..addOnPlatformViewCreatedListener(controller._attach)
          ..create();
        return view;
      },
    );
  }
}

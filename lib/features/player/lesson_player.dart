import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/api/api_exception.dart';
import '../../core/api/nova_api.dart';
import '../../core/desktop/desktop_layout.dart';
import '../../core/i18n/nova_strings.dart';
import '../../core/security/capture_shield.dart';
import '../../core/utils/app_lifecycle.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/nova_colors.dart';
import '../../core/theme/nova_typography.dart';
import '../../core/widgets/nova_scene_image.dart';
import '../../core/widgets/pressable_scale.dart';
import '../../data/json.dart';
import '../../data/models.dart';
import '../../data/playback_diagnostics.dart';
import '../../data/playback_models.dart';
import 'playback_rules.dart';
import 'protected_video.dart';

enum _Stage { idle, checking, playing, failed }

/// Protected lesson player, the mobile counterpart of the web
/// `ProtectedVideoPlayer`: nothing plays until the Student taps
/// "Check & play"; then access is authorized, the device's DRM level is
/// checked against the server policy, and the DASH stream plays under
/// Widevine with the server watermark on top.
///
/// D-070: when the Admin allows it (mode B), a device that cannot play
/// DRM — iPhone until FairPlay, Android without hardware Widevine, or a
/// DRM/decoder failure at runtime — continues on the clear HLS copy with
/// the watermark; mode C serves that copy to everyone.
///
/// Owner decision 2026-10-30: a network cut while watching resumes by itself
/// at the same second ([VideoAutoResume]), with a fresh authorization.
class LessonPlayer extends StatefulWidget {
  const LessonPlayer({
    super.key,
    required this.course,
    required this.lesson,
    required this.onProgress,
    this.fullscreen = false,
    this.onToggleFullscreen,
  });

  /// D-132: a past Live plays here too, as the Lesson it became.
  final Course course;
  final Lesson lesson;

  /// A saved `/progress` response (resume, %, completed) for the lesson.
  final ValueChanged<Json> onProgress;

  String get mediaKey => 'lesson-${lesson.id}';
  final bool fullscreen;
  final VoidCallback? onToggleFullscreen;

  @override
  State<LessonPlayer> createState() => _LessonPlayerState();
}

class _LessonPlayerState extends State<LessonPlayer> with WidgetsBindingObserver {
  /// A clear copy still being prepared is retried on its own (web).
  static const Duration clearUnavailableRetry = Duration(seconds: 20);

  _Stage _stage = _Stage.idle;
  String _phaseKey = 'player.phaseAccess';
  String? _failure;

  /// Automatic resumes since the picture last played well
  /// ([VideoAutoResume], owner decision 2026-10-30).
  int _autoResumes = 0;
  Timer? _autoResumeTimer;

  /// An automatic resume is waiting or starting: "Reconnecting…" instead
  /// of an error, until the picture plays again.
  bool _reconnecting = false;

  /// An attempt due while NOVA was off screen runs on its return, so no
  /// video starts behind another app.
  VoidCallback? _resumeWhenBack;

  /// Time since the cut being recovered, for its trace.
  final Stopwatch _cutClock = Stopwatch();

  /// The second the last automatic resume started from.
  Duration? _resumedFrom;

  /// The clear-copy reason [_auth] was asked with: an automatic resume
  /// keeps the same delivery.
  String? _authRequested;

  /// The failure is shown with neutral wording (clear copy, or modes B/C):
  /// it never speaks of protected media (D-077).
  bool _failureClear = false;

  /// iPhone: the protected stream is FairPlay HLS (D-118).
  bool _fairPlay = false;

  /// PC app: hardware PlayReady SL3000 for this playback (else SL2000).
  bool _playReadyHardware = false;

  /// Keeps the picture (and its native player) when fullscreen moves it to
  /// another place in the tree: without it a second player would start.
  final GlobalKey _boxKey = GlobalKey();
  Timer? _clearRetry;

  /// D-077: a protected picture that never starts goes clear in mode B.
  Timer? _startWatch;
  final Stopwatch _startClock = Stopwatch();
  String? _reportedFailure;
  PlaybackAuthorization? _auth;

  /// The Lesson [_auth] belongs to: the Lesson page keeps this player when
  /// the Student moves to another Lesson, and the last second of the one
  /// left is still saved under its own id and session (D-134).
  int? _authLesson;
  int _start = 0;

  /// The picture has reached the resume second once. Before that it may
  /// still report 0, and saving it would erase the Student's place.
  bool _resumeReached = false;
  ProtectedVideoController? _video;
  ProgressReporter? _reporter;
  bool _saving = false;

  /// One report at a time; the latest second asked meanwhile follows it.
  _Report? _queued;
  bool _durationChecked = false;

  final WatermarkPlacer _placer = WatermarkPlacer();
  WatermarkSpot _spot = const WatermarkSpot(top: 0.12, inset: 0.06, right: false);
  Timer? _watermarkTimer;

  /// Owner, 2026-11-21: nothing over the video until the Student taps it;
  /// a tap shows the controls for 3 s.
  bool _controls = false;
  Timer? _hideTimer;
  double _speed = 1;
  int _quality = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    CaptureMonitor.instance.addListener(_onCapture);
    if (isDesktopApp) HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void didUpdateWidget(LessonPlayer old) {
    super.didUpdateWidget(old);
    if (old.fullscreen != widget.fullscreen) unawaited(_video?.setFill(widget.fullscreen));
    if (old.mediaKey != widget.mediaKey) _reset();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    CaptureMonitor.instance.removeListener(_onCapture);
    if (isDesktopApp) HardwareKeyboard.instance.removeHandler(_onKey);
    _clearRetry?.cancel();
    _autoResumeTimer?.cancel();
    _teardown();
    super.dispose();
  }

  // Lifecycle -----------------------------------------------------------

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (leftScreen(state)) {
      _pauseAndSave();
    } else {
      final VoidCallback? attempt = _resumeWhenBack;
      _resumeWhenBack = null;
      attempt?.call();
    }
  }

  /// iOS screen recording/mirroring: stop protected playback (the app
  /// is already blurred by CaptureShield).
  void _onCapture() {
    if (CaptureMonitor.instance.captured) _pauseAndSave();
  }

  void _pauseAndSave() {
    final ProtectedVideoController? video = _video;
    if (video == null) return;
    video.pause();
    _save(video.value.position.inSeconds, force: true);
  }

  void _reset() {
    _clearRetry?.cancel();
    _stopAutoResume();
    _teardown();
    setState(() {
      _stage = _Stage.idle;
      _failure = null;
      _auth = null;
      _authLesson = null;
      _reportedFailure = null;
    });
  }

  void _teardown() {
    final ProtectedVideoController? video = _video;
    if (video != null) {
      _save(video.value.position.inSeconds, force: true);
      video
        ..removeListener(_onVideo)
        ..dispose();
    }
    _video = null;
    _watermarkTimer?.cancel();
    _hideTimer?.cancel();
    _startWatch?.cancel();
  }

  String get _content => 'lesson';
  NovaApi? get _diagnosticsApi => AppState.instance.learning.api;
  int get _contentId => widget.lesson.id;

  /// Texts may speak of protection only in a known mode A (D-077).
  bool get _neutral {
    final PlaybackAuthorization? auth = _auth;
    if (auth != null) return auth.clear || auth.clearDeliveryAvailable;
    return ClearDeliveryMemory.videoNeutral;
  }

  /// The Admin's Videos switch, learnt from each authorization.
  static void _learnMode(PlaybackAuthorization auth, {required bool requestedClear}) {
    ClearDeliveryMemory.videoMode = auth.clear
        ? (requestedClear ? 'drm_with_clear_fallback' : 'clear')
        : auth.clearDeliveryAvailable
            ? 'drm_with_clear_fallback'
            : 'drm_only';
  }

  // Start ---------------------------------------------------------------

  /// The Student's own start or retry: three fresh automatic resumes.
  Future<void> _checkAndPlay() {
    _stopAutoResume();
    return _begin();
  }

  void _stopAutoResume() {
    _autoResumeTimer?.cancel();
    _resumeWhenBack = null;
    _reconnecting = false;
    _autoResumes = 0;
    _resumedFrom = null;
  }

  /// Plans the next automatic resume at [at] after a network cut
  /// ([VideoAutoResume]); false once the three attempts are spent, and the
  /// caller shows the error. The new start asks for a new authorization,
  /// hence a new playback session, before any progress is saved.
  bool _autoResume(String category, {required String phase, required Duration at, int? code, int? httpStatus}) {
    final Duration? delay = VideoAutoResume.delay(_autoResumes);
    if (delay == null) {
      if (_autoResumes > 0) {
        _traceAutoResume('exhausted', category: category, phase: phase, code: code, httpStatus: httpStatus,
            waitedMs: _cutClock.elapsedMilliseconds);
      }
      return false;
    }
    if (_autoResumes == 0) {
      _cutClock
        ..reset()
        ..start();
    }
    _autoResumes++;
    _traceAutoResume('scheduled', category: category, phase: phase, code: code, httpStatus: httpStatus,
        waitedMs: delay.inMilliseconds);
    final String? requested = _authRequested;
    _clearRetry?.cancel();
    _teardown();
    _resumeWhenBack = null;
    setState(() {
      _stage = _Stage.checking;
      _failure = null;
      _reconnecting = true;
    });
    void attempt() {
      if (mounted && _reconnecting && _stage == _Stage.checking) {
        _begin(clearReason: requested, resumeAt: at, reconnect: true);
      }
    }

    _autoResumeTimer?.cancel();
    _autoResumeTimer = Timer(delay, () {
      final AppLifecycleState? life = WidgetsBinding.instance.lifecycleState;
      if (life != null && leftScreen(life)) {
        _resumeWhenBack = attempt;
      } else {
        attempt();
      }
    });
    return true;
  }

  /// PC app (2026-11-27): a probe without an answer in time plays SL2000
  /// (`software_fallback`); one that found no PlayReady, or whose WebView2
  /// failed, asks for the clear copy (`clear_fallback`).
  void _traceWindowsProbe() {
    final String? answer = WindowsProbe.answer;
    if (answer == null || answer == 'SL3000' || answer == 'SL2000') return;
    final bool clear = answer != 'unknown';
    reportPlaybackDiagnostic(
      _diagnosticsApi,
      content: _content,
      contentId: _contentId,
      event: clear ? 'clear_fallback' : 'software_fallback',
      reason: clear ? 'no_drm' : 'probe_timeout',
      category: 'probe_$answer',
      phase: 'capability',
      probeMs: WindowsProbe.waitedMs,
      drm: !clear,
      neutral: _neutral,
      clear: clear,
    );
  }

  /// PC app (2026-11-27): what the player page drew after 10 s of playback;
  /// `waited_ms` is the time the page was hidden.
  void _tracePicture(PictureCheck check, {required bool clear}) {
    reportPlaybackDiagnostic(
      _diagnosticsApi,
      content: _content,
      contentId: _contentId,
      event: check.blackClearPicture(clear: clear) ? 'drm_no_picture' : 'drm_played_10s',
      reason: check.visible ? 'page_visible' : 'page_hidden',
      category: 'picture',
      phase: check.presented > 0 ? 'presented' : 'not_presented',
      waitedMs: check.hiddenMs >= 0 ? check.hiddenMs : null,
      playedMs: check.playedMs,
      framesDecoded: check.decoded,
      framesDropped: check.dropped,
      drm: !clear,
      neutral: _neutral,
      clear: clear,
    );
  }

  void _traceAutoResume(String reason, {String? category, String? phase, int? code, int? httpStatus, int? waitedMs}) {
    final PlaybackAuthorization? auth = _auth;
    reportPlaybackDiagnostic(
      _diagnosticsApi,
      content: _content,
      contentId: _contentId,
      event: 'auto_resume',
      reason: reason,
      category: category,
      phase: phase,
      code: code,
      httpStatus: httpStatus,
      attempt: _autoResumes,
      waitedMs: waitedMs,
      drm: auth != null && !auth.clear,
      neutral: _neutral,
      clear: auth?.clear ?? false,
    );
  }

  /// Authorizes and starts playback. [clearReason] asks for the clear copy
  /// (`no_drm` / `drm_error`), defaulting to this session's remembered
  /// fallback; [resumeAt] continues where a failed DRM picture stopped.
  /// [reconnect]: an automatic resume after a network cut, at [resumeAt]
  /// whatever the delivery.
  Future<void> _begin({String? clearReason, Duration? resumeAt, bool reconnect = false}) async {
    final AppState app = AppScope.of(context);
    _clearRetry?.cancel();
    _autoResumeTimer?.cancel();
    _teardown();
    setState(() {
      _stage = _Stage.checking;
      _failure = null;
      _failureClear = false;
      _phaseKey = 'player.phaseAccess';
      _durationChecked = false;
    });

    final DrmSupport support = await detectDrmSupport();
    if (!mounted) return;
    if (isWindowsApp) _traceWindowsProbe();
    // A device with no usable DRM (Android without Widevine) asks for the
    // clear copy straight away; mode A refuses it and the device verdict
    // stands.
    final String? noDrm = switch (support) {
      DrmSupport.none || DrmSupport.unsupported => 'capability',
      _ => null,
    };
    final String? requested = clearReason ?? ClearDeliveryMemory.video ?? (noDrm == null ? null : 'no_drm');

    final PlaybackAuthorization auth;
    try {
      auth = await app.learning.playback(widget.lesson.id, clear: requested != null);
    } on ApiException catch (error) {
      if (!mounted) return;
      if (error.code == 'VIDEO_CLEAR_DELIVERY_DISABLED') {
        // The Admin requires DRM again (mode A): forget the fallback.
        ClearDeliveryMemory.video = null;
        ClearDeliveryMemory.videoMode = 'drm_only';
        if (noDrm != null) return _fail(noDrm);
        return _begin(resumeAt: reconnect ? resumeAt : null, reconnect: reconnect);
      }
      if (error.code == 'VIDEO_CLEAR_COPY_UNAVAILABLE') {
        _fail('clear_unavailable', clear: true, phase: 'authorizing', httpStatus: error.status);
        _clearRetry = Timer(clearUnavailableRetry, () {
          if (mounted && _stage == _Stage.failed) _begin(clearReason: requested, resumeAt: resumeAt);
        });
        return;
      }
      // No network yet: the automatic resume tries again.
      if (reconnect && error.isNetwork &&
          _autoResume('timeout', phase: 'authorizing', at: resumeAt ?? Duration(seconds: _start))) {
        return;
      }
      return _fail(
        switch (error.code) {
          'PROTECTED_VIDEO_NOT_READY' || 'LIVE_REPLAY_NOT_READY' => 'processing',
          'TOO_MANY_REQUESTS' => 'rate',
          // D-165: videos paused for an hour, or until midnight (`details.reason` = `day`).
          'PLAYBACK_PAUSED' => playbackPausedCategory(error.details),
          _ when error.status == 403 => 'access',
          _ when error.status == 401 => 'session_expired',
          _ when error.isNetwork => 'timeout',
          _ => 'delivery',
        },
        clear: requested != null || ClearDeliveryMemory.videoNeutral,
        phase: 'authorizing',
        httpStatus: error.status,
      );
    }
    if (!mounted) return;
    _learnMode(auth, requestedClear: requested != null);

    if (!auth.clear) {
      // Strict mode licenses hardware Widevine only; software is allowed
      // only when the server says so — same rule as the web selection.
      setState(() => _phaseKey = auth.clearDeliveryAvailable ? 'player.clearChecking' : 'player.phaseDevice');
      // iPhone: FairPlay only while the server offers it (D-118).
      final String? refusal = noDrm ??
          (support == DrmSupport.fairplay && !auth.hasFairPlay ? 'ios_blocked' : null) ??
          (support == DrmSupport.software && (auth.strict || !auth.softwareFallback) ? 'security' : null);
      if (refusal != null) {
        if (!auth.clearDeliveryAvailable) return _fail(refusal, phase: 'capability');
        ClearDeliveryMemory.video = 'no_drm';
        reportPlaybackDiagnostic(
        _diagnosticsApi,
          content: _content,
          contentId: _contentId,
          event: 'clear_fallback',
          reason: 'no_drm',
          category: refusal,
          phase: 'capability',
        );
        return _begin(clearReason: 'no_drm', resumeAt: resumeAt, reconnect: reconnect);
      }
    }

    setState(() => _phaseKey =
        auth.clear || auth.clearDeliveryAvailable ? 'player.clearLoading' : 'player.phaseMedia');
    // D-134: the server's resume is the last second seen, also for a
    // finished Lesson; `watch_again` no longer restarts it at 0.
    final int start = safeResumeSeconds(
      (auth.clear || reconnect) && resumeAt != null ? resumeAt.inSeconds : auth.resumeSeconds,
      auth.durationSeconds,
    );
    final ProtectedVideoController video = ProtectedVideoController()..addListener(_onVideo);
    if (widget.fullscreen) unawaited(video.setFill(true));
    if (isWindowsApp) video.onPictureCheck = (PictureCheck check) => _tracePicture(check, clear: auth.clear);
    if (reconnect) _resumedFrom = Duration(seconds: start);
    setState(() {
      _auth = auth;
      _authRequested = requested;
      _authLesson = widget.lesson.id;
      _fairPlay = support == DrmSupport.fairplay;
      _playReadyHardware = support == DrmSupport.hardware && auth.playreadyHardware;
      _start = start;
      _resumeReached = start == 0;
      _video = video;
      _reporter = ProgressReporter(initialSeconds: start);
      _stage = _Stage.playing;
      _controls = false;
    });
    _moveWatermark();
    _scheduleHide();
    if (!auth.clear && auth.clearDeliveryAvailable) _watchProtectedStart(video, Duration(seconds: start));
  }

  /// Mode B: a protected picture that never starts although media is
  /// buffered is a DRM failure too (D-077).
  void _watchProtectedStart(ProtectedVideoController video, Duration start) {
    _startWatch?.cancel();
    _startClock
      ..reset()
      ..start();
    _startWatch = Timer.periodic(const Duration(seconds: 3), (Timer timer) {
      final VideoState state = video.value;
      if (_video != video || state.firstFrame || _startClock.elapsed > ProtectedStartWatch.giveUp) {
        timer.cancel();
        return;
      }
      if (ProtectedStartWatch.stuck(
        elapsed: _startClock.elapsed,
        firstFrame: state.firstFrame,
        start: start,
        position: state.position,
        buffered: state.buffered,
      )) {
        timer.cancel();
        _failOrFallback('decode', phase: 'first_frame');
      }
    });
  }

  /// Handles a player failure once, after the controller's notification
  /// (the handling disposes that controller).
  void _afterNotification(ProtectedVideoController video, String category) {
    video.removeListener(_onVideo);
    scheduleMicrotask(() {
      if (mounted && _video == video) _failOrFallback(category);
    });
  }

  /// D-077: in mode B any failure of the protected playback continues on
  /// the clear copy from the same position; only a refused authorization
  /// is shown. A protected copy that could not be fetched concerns this
  /// video only and is not remembered for the device.
  void _failOrFallback(String category, {String phase = 'streaming'}) {
    final PlaybackAuthorization? auth = _auth;
    final VideoState? state = _video?.value;
    final String? reason = auth != null && !auth.clear && auth.clearDeliveryAvailable
        ? clearFallbackReason(category)
        : null;
    // Before the picture reached the resume second it may still report 0.
    final Duration at = _resumeReached ? state?.position ?? Duration.zero : Duration(seconds: _start);
    if (reason != null) {
      if (reason != 'media_unavailable') ClearDeliveryMemory.video = reason;
      reportPlaybackDiagnostic(
        _diagnosticsApi,
        content: _content,
        contentId: _contentId,
        event: 'clear_fallback',
        reason: reason,
        category: category,
        phase: phase,
        code: state?.errorCode,
        drm: true,
      );
      _begin(clearReason: reason, resumeAt: at);
      return;
    }
    if (state != null &&
        VideoAutoResume.qualifies(category: state.errorCategory, kind: state.errorKind, code: state.errorCode) &&
        _autoResume(category, phase: phase, at: at, code: state.errorCode)) {
      return;
    }
    _fail(category, clear: (auth?.clear ?? false) || _neutral, phase: phase, code: state?.errorCode);
  }

  void _fail(String category, {bool clear = false, String? phase, int? code, int? httpStatus}) {
    final bool protectedAttempt = !(_auth?.clear ?? true);
    _autoResumeTimer?.cancel();
    _resumeWhenBack = null;
    _reconnecting = false;
    _teardown();
    // One trace per kind of failure: a copy still being prepared retries
    // every 20 s (web).
    if (_reportedFailure != category) {
      _reportedFailure = category;
      reportPlaybackDiagnostic(
        _diagnosticsApi,
        content: _content,
        contentId: _contentId,
        event: 'error_shown',
        category: category,
        phase: phase,
        code: code,
        httpStatus: httpStatus,
        drm: protectedAttempt,
        neutral: clear,
        clear: !protectedAttempt,
      );
    }
    if (mounted) {
      setState(() {
        _stage = _Stage.failed;
        _failure = category;
        _failureClear = clear;
      });
    }
  }

  // Playback ------------------------------------------------------------

  void _onVideo() {
    final ProtectedVideoController? video = _video;
    final PlaybackAuthorization? auth = _auth;
    if (video == null || auth == null) return;
    final VideoState state = video.value;

    if (state.errorCategory != null) {
      return _afterNotification(video, switch (state.errorCategory!) {
        'expired' => 'session_expired',
        'behind_live' => 'delivery',
        final String category => category,
      });
    }

    if (!_durationChecked && state.duration > Duration.zero) {
      _durationChecked = true;
      if (!durationMatches(auth.durationSeconds, state.duration.inMilliseconds / 1000)) {
        return _afterNotification(video, 'decode');
      }
    }

    final int seconds = state.position.inSeconds;
    if (!_resumeReached && seconds >= _start - 2) _resumeReached = true;
    if (_reconnecting && state.playing) {
      _reconnecting = false;
      _traceAutoResume('resumed', waitedMs: _cutClock.elapsedMilliseconds);
    }
    final Duration? resumedFrom = _resumedFrom;
    if (resumedFrom != null && state.playing && state.position - resumedFrom >= VideoAutoResume.recovered) {
      // Played well again: a later cut gets three fresh attempts.
      _autoResumes = 0;
      _resumedFrom = null;
    }
    if (state.phase == 'ended') {
      _save(state.duration.inSeconds, force: true);
    } else if (!state.playing && state.phase == 'ready') {
      _save(seconds, force: true);
    } else if (_reporter?.due(seconds) ?? false) {
      _save(seconds);
    }
    if (mounted) setState(() {});
  }

  /// Saves [seconds] as the place to resume (D-134: wherever the Student
  /// is, after a jump too); the server alone turns it into progress.
  Future<void> _save(int seconds, {bool force = false}) async {
    final PlaybackAuthorization? auth = _auth;
    final ProgressReporter? reporter = _reporter;
    final int? lessonId = _authLesson;
    if (auth == null || reporter == null || lessonId == null || !_resumeReached) return;
    if (auth.progressSession.isEmpty) return;
    if (!force && !reporter.due(seconds)) return;
    if (force && seconds == reporter.lastSaved) return;
    reporter.saved(seconds);
    await _send((lesson: lessonId, auth: auth, seconds: seconds));
  }

  Future<void> _send(_Report report) async {
    if (_saving) {
      _queued = report;
      return;
    }
    _saving = true;
    try {
      final Json row = await AppState.instance.learning.saveProgress(
        report.lesson,
        positionSeconds: report.seconds,
        session: report.auth.progressSession,
      );
      widget.onProgress(row);
    } on ApiException catch (error) {
      // The progress session expired or was replaced: playback must be
      // re-authorized before anything else is recorded (an automatic
      // resume is already doing so).
      if (error.code == 'PLAYBACK_SESSION_INVALID' && mounted && identical(_auth, report.auth) && !_reconnecting) {
        _fail('session_expired');
      }
    } finally {
      _saving = false;
      final _Report? queued = _queued;
      _queued = null;
      if (queued != null) unawaited(_send(queued));
    }
  }

  /// A seek by the Student is saved at once, wherever it lands.
  void _seek(Duration target) {
    final ProtectedVideoController? video = _video;
    if (video == null) return;
    final Duration to = target < Duration.zero ? Duration.zero : target;
    video.seekTo(to);
    _resumeReached = true;
    _save(to.inSeconds, force: true);
  }

  void _moveWatermark() {
    _watermarkTimer?.cancel();
    final PlaybackAuthorization? auth = _auth;
    if (auth == null) return;
    setState(() => _spot = _placer.next());
    // The clear copy moves its watermark as often as software DRM (web).
    _watermarkTimer = Timer(
      _placer.interval(softwareFallback: auth.softwareFallback || auth.clear),
      () => mounted ? _moveWatermark() : null,
    );
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && (_video?.value.playing ?? false)) setState(() => _controls = false);
    });
  }

  void _toggleControls() {
    setState(() => _controls = !_controls);
    if (_controls) _scheduleHide();
  }

  void _togglePlay() {
    final ProtectedVideoController? video = _video;
    if (video == null) return;
    video.value.playing ? video.pause() : video.play();
    _scheduleHide();
  }

  /// D-193, PC app: the video players' keys — Space or K play/pause, F full
  /// screen, ← and → 10 s back and forward — while this page is in front,
  /// the video plays and nothing is being typed (Esc leaves full screen
  /// through the page's back handling).
  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted || _stage != _Stage.playing || _video == null) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final BuildContext? focused = FocusManager.instance.primaryFocus?.context;
    if (focused != null && focused.findAncestorWidgetOfExactType<EditableText>() != null) return false;
    final LogicalKeyboardKey key = event.logicalKey;
    if (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK) {
      _togglePlay();
    } else if (key == LogicalKeyboardKey.keyF && widget.onToggleFullscreen != null) {
      widget.onToggleFullscreen!();
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      _skip(-10);
    } else if (key == LogicalKeyboardKey.arrowRight) {
      _skip(10);
    } else {
      return false;
    }
    if (!_controls) setState(() => _controls = true);
    return true;
  }

  void _skip(int seconds) {
    final ProtectedVideoController? video = _video;
    if (video == null) return;
    _seek(video.value.position + Duration(seconds: seconds));
    _scheduleHide();
  }

  Future<void> _openSettings() async {
    final ProtectedVideoController? video = _video;
    if (video == null) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (BuildContext context) => _SettingsSheet(
        speed: _speed,
        quality: _quality,
        heights: video.value.heights,
        onSpeed: (double speed) {
          setState(() => _speed = speed);
          video.setSpeed(speed);
        },
        onQuality: (int height) {
          setState(() => _quality = height);
          video.setQuality(height);
        },
      ),
    );
  }

  // UI ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final Widget box = ColoredBox(
      key: _boxKey,
      color: Colors.black,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_stage == _Stage.playing && _auth != null && _video != null)
            ProtectedVideoView(
              // One native view per controller (see LivePlayer).
              key: ObjectKey(_video),
              manifest: _auth!.clear
                  ? _auth!.manifestUrl
                  : _fairPlay
                      ? _auth!.hlsUrl
                      : _auth!.dashUrl,
              clear: _auth!.clear,
              licenseUrl: isWindowsApp
                  ? _auth!.playreadyLicenseUrl
                  : _fairPlay
                      ? _auth!.fairplayLicenseUrl
                      : _auth!.widevineLicenseUrl,
              certificateUrl: _fairPlay ? _auth!.fairplayCertificateUrl : '',
              keySystem: _playReadyHardware ? playReadyHardwareKeySystem : playReadyKeySystem,
              robustness: _playReadyHardware ? '3000' : '2000',
              token: _auth!.drmToken,
              startSeconds: _start,
              maxHeight: _auth!.clear ? null : _auth!.maxHeight,
              controller: _video!,
            )
          else
            Opacity(
              opacity: _stage == _Stage.idle ? 1 : 0.35,
              child: NovaSceneImage(
                scene: widget.course.scene,
                image: widget.course.image,
                icon: widget.course.icon,
                iconScale: 0.9,
              ),
            ),
          if (_stage == _Stage.playing) ..._playingLayers(context),
          if (_stage == _Stage.idle) _center(_checkButton(context)),
          if (_stage == _Stage.checking) _center(_checking(context)),
          if (_stage == _Stage.failed) _center(_failed(context)),
        ],
      ),
    );

    if (widget.fullscreen) return box;
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: AspectRatio(aspectRatio: 16 / 9, child: box),
    );
  }

  List<Widget> _playingLayers(BuildContext context) {
    final PlaybackAuthorization auth = _auth!;
    final VideoState state = _video!.value;
    final Duration duration = state.duration > Duration.zero
        ? state.duration
        : Duration(milliseconds: (auth.durationSeconds * 1000).round());

    return [
      // The watermark is drawn over the video and the controls, never
      // under them, and ignores touches (web: pointer-events none).
      LayoutBuilder(
        builder: (BuildContext context, BoxConstraints box) => IgnorePointer(
          child: Stack(
            children: [
              AnimatedPositioned(
                duration: const Duration(milliseconds: 1200),
                curve: Curves.easeInOutCubic,
                top: box.maxHeight * _spot.top,
                left: _spot.right ? null : box.maxWidth * _spot.inset,
                right: _spot.right ? box.maxWidth * _spot.inset : null,
                child: PlayerWatermark(
                  name: auth.watermarkName.isNotEmpty
                      ? auth.watermarkName
                      : AppScope.of(context).profile?.fullName ?? '',
                  phone: auth.watermarkPhone.isNotEmpty
                      ? auth.watermarkPhone
                      : AppScope.of(context).profile?.phone ?? '',
                  session: auth.watermarkSession.isEmpty
                      ? _placer.rotationTag
                      : '${auth.watermarkSession}-${_placer.rotationTag}',
                  strong: auth.softwareFallback || auth.clear,
                ),
              ),
            ],
          ),
        ),
      ),
      if (state.phase == 'buffering' || state.phase == 'idle')
        Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
              ),
              if (_reconnecting) ...[
                const SizedBox(height: 12),
                Text(context.tr('live.reconnecting'), style: _noticeStyle),
              ],
            ],
          ),
        ),
      Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _toggleControls,
          onDoubleTapDown: (TapDownDetails d) => _skip(
            d.localPosition.dx < (context.size?.width ?? 0) / 2 ? -10 : 10,
          ),
        ),
      ),
      AnimatedOpacity(
        duration: const Duration(milliseconds: 200),
        opacity: _controls ? 1 : 0,
        child: IgnorePointer(
          ignoring: !_controls,
          child: _Controls(
            state: state,
            duration: duration,
            fullscreen: widget.fullscreen,
            onPlay: _togglePlay,
            onBack: () => _skip(-10),
            onForward: () => _skip(10),
            onSeek: (Duration d) {
              _seek(d);
              _scheduleHide();
            },
            onSettings: _openSettings,
            onFullscreen: widget.onToggleFullscreen,
          ),
        ),
      ),
    ];
  }

  static const TextStyle _noticeStyle = TextStyle(
    fontFamily: 'Geist',
    fontWeight: FontWeight.w600,
    fontSize: 13,
    color: Colors.white,
  );

  Widget _center(Widget child) => Center(
        child: Padding(padding: const EdgeInsets.all(20), child: child),
      );

  Widget _checkButton(BuildContext context) {
    return PressableScale(
      onTap: _checkAndPlay,
      pressedScale: 0.94,
      semanticLabel: context.tr(_neutral ? 'player.play' : 'player.checkPlay'),
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 20, 12),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(100),
          border: Border.all(color: Colors.white.withValues(alpha: 0.25)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.play_arrow_rounded, size: 26, color: Colors.white),
            const SizedBox(width: 8),
            Text(
              context.tr(_neutral ? 'player.play' : 'player.checkPlay'),
              style: const TextStyle(
                fontFamily: 'Geist',
                fontWeight: FontWeight.w700,
                fontSize: 14,
                color: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _checking(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(
          width: 30,
          height: 30,
          child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
        ),
        const SizedBox(height: 14),
        Text(
          context.tr(_reconnecting ? 'live.reconnecting' : _phaseKey),
          textAlign: TextAlign.center,
          style: _noticeStyle,
        ),
      ],
    );
  }

  Widget _failed(BuildContext context) {
    final String category = _failure ?? 'delivery';
    final bool retryable = category != 'ios_blocked' && category != 'security' &&
        category != 'capability' && category != 'access';
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          category == 'processing' || category == 'clear_unavailable'
              ? Icons.hourglass_top_rounded
              : Icons.shield_outlined,
          size: 30,
          color: Colors.white,
        ),
        const SizedBox(height: 10),
        Text(
          context.tr(playerFailureKey(category, clear: _failureClear)),
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontFamily: 'Geist',
            fontWeight: FontWeight.w600,
            fontSize: 13,
            height: 1.4,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 12),
        if (retryable)
          PressableScale(
            onTap: _checkAndPlay,
            semanticLabel: context.tr('common.retry'),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(100),
              ),
              child: Text(
                context.tr('common.retry'),
                style: NovaTypography.textTheme.labelMedium!.copyWith(color: NovaColors.ink950),
              ),
            ),
          )
        else
          Text(
            _auth?.supportUrl ?? 'noova.elearning@gmail.com',
            style: TextStyle(
              fontFamily: 'Geist',
              fontSize: 12,
              color: Colors.white.withValues(alpha: 0.75),
            ),
          ),
      ],
    );
  }
}

/// D-165: the failure category of a 403 PLAYBACK_PAUSED, from its `details.reason`.
String playbackPausedCategory(Object? details) =>
    details is Map && details['reason'] == 'day' ? 'paused_day' : 'paused_hour';

/// String key of a playback failure. On the clear copy the messages never
/// speak of protected media (web `getLocalizedClearFailureMessage`).
String playerFailureKey(String category, {required bool clear}) {
  if (category == 'clear_unavailable' ||
      category == 'access' ||
      category == 'rate' ||
      category == 'decoder' ||
      category.startsWith('paused_')) {
    return 'player.err.$category';
  }
  if (!clear) return 'player.err.$category';
  return switch (category) {
    'processing' || 'timeout' || 'session_expired' || 'decode' => 'player.clearErr.$category',
    _ => 'player.clearErr.delivery',
  };
}

/// Full name, full phone and the rotating session reference (D-029).
class PlayerWatermark extends StatelessWidget {
  const PlayerWatermark({
    super.key,
    required this.name,
    required this.phone,
    required this.session,
    required this.strong,
  });

  final String name;
  final String phone;
  final String session;

  /// Stronger contrast under software DRM, as on the web.
  final bool strong;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: strong ? 0.6 : 0.46),
        borderRadius: BorderRadius.circular(8),
      ),
      child: DefaultTextStyle(
        style: TextStyle(
          fontFamily: 'Geist',
          fontWeight: FontWeight.w700,
          fontSize: 10.5,
          height: 1.35,
          color: Colors.white.withValues(alpha: strong ? 0.9 : 0.78),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(name),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.shield_rounded, size: 10, color: Colors.white.withValues(alpha: 0.78)),
                const SizedBox(width: 3),
                Text('$phone · $session'),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Controls extends StatefulWidget {
  const _Controls({
    required this.state,
    required this.duration,
    required this.fullscreen,
    required this.onPlay,
    required this.onBack,
    required this.onForward,
    required this.onSeek,
    required this.onSettings,
    required this.onFullscreen,
  });

  final VideoState state;
  final Duration duration;
  final bool fullscreen;
  final VoidCallback onPlay;
  final VoidCallback onBack;
  final VoidCallback onForward;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onSettings;
  final VoidCallback? onFullscreen;

  @override
  State<_Controls> createState() => _ControlsState();
}

/// Media controls read left to right in every language (Material: playback and its timeline are never mirrored):
/// in Arabic the clock showed the duration first and the bar filled from the right (D-137).
class _ControlsState extends State<_Controls> {
  /// Where the finger is on the bar while dragging; the picture seeks on release.
  double? _drag;

  @override
  Widget build(BuildContext context) {
    final double total = widget.duration.inMilliseconds.toDouble();
    final double position = _drag ?? widget.state.position.inMilliseconds.clamp(0, total).toDouble();

    return Directionality(
      textDirection: TextDirection.ltr,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0x00000000), Color(0x00000000), Color(0xAA000000)],
            stops: [0, 0.55, 1],
          ),
        ),
        child: Stack(
          children: [
            Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _RoundButton(icon: Icons.replay_10_rounded, label: '-10 s', onTap: widget.onBack),
                  const SizedBox(width: 22),
                  _RoundButton(
                    icon: widget.state.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    label: widget.state.playing ? 'Pause' : 'Play',
                    size: 60,
                    onTap: widget.onPlay,
                  ),
                  const SizedBox(width: 22),
                  _RoundButton(icon: Icons.forward_10_rounded, label: '+10 s', onTap: widget.onForward),
                ],
              ),
            ),
            Positioned(
              left: 12,
              right: 6,
              bottom: 4,
              child: Row(
                children: [
                  Text(
                    '${clockLabel(Duration(milliseconds: position.round()))} / ${clockLabel(widget.duration)}',
                    style: const TextStyle(
                      fontFamily: 'Geist',
                      fontWeight: FontWeight.w600,
                      fontSize: 11,
                      color: Colors.white,
                    ),
                  ),
                  Expanded(
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 3,
                        activeTrackColor: NovaColors.accent,
                        inactiveTrackColor: Colors.white.withValues(alpha: 0.28),
                        thumbColor: Colors.white,
                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                        overlayShape: SliderComponentShape.noOverlay,
                      ),
                      child: Slider(
                        value: total <= 0 ? 0 : position,
                        max: total <= 0 ? 1 : total,
                        onChanged: total <= 0 ? null : (double v) => setState(() => _drag = v),
                        onChangeEnd: (double v) {
                          setState(() => _drag = null);
                          widget.onSeek(Duration(milliseconds: v.round()));
                        },
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: widget.onSettings,
                    tooltip: context.tr('player.settings'),
                    icon: const Icon(Icons.tune_rounded, color: Colors.white, size: 20),
                  ),
                  if (widget.onFullscreen != null)
                    IconButton(
                      onPressed: widget.onFullscreen,
                      tooltip: context.tr('player.fullscreen'),
                      icon: Icon(
                        widget.fullscreen ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
                        color: Colors.white,
                        size: 22,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RoundButton extends StatelessWidget {
  const _RoundButton({required this.icon, required this.label, required this.onTap, this.size = 46});

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final double size;

  @override
  Widget build(BuildContext context) {
    return PressableScale(
      onTap: onTap,
      pressedScale: 0.9,
      semanticLabel: label,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.4),
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: Colors.white, size: size * 0.55),
      ),
    );
  }
}

/// Speeds and quality, the same choices as the web settings menu.
class _SettingsSheet extends StatelessWidget {
  const _SettingsSheet({
    required this.speed,
    required this.quality,
    required this.heights,
    required this.onSpeed,
    required this.onQuality,
  });

  final double speed;
  final int quality;
  final List<int> heights;
  final ValueChanged<double> onSpeed;
  final ValueChanged<int> onQuality;

  static const List<double> _speeds = <double>[0.75, 1, 1.25, 1.5, 2];

  @override
  Widget build(BuildContext context) {
    Widget chip(String label, bool selected, VoidCallback onTap) => PressableScale(
          onTap: () {
            onTap();
            Navigator.of(context).pop();
          },
          semanticLabel: label,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(
              color: selected ? NovaColors.ink950 : NovaColors.subtleFill,
              borderRadius: BorderRadius.circular(100),
            ),
            child: Text(
              label,
              style: NovaTypography.textTheme.labelMedium!.copyWith(
                color: selected ? Colors.white : NovaColors.textStrong,
              ),
            ),
          ),
        );

    return Container(
      margin: const EdgeInsets.all(10),
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.paddingOf(context).bottom),
      decoration: BoxDecoration(
        color: NovaColors.paperCard,
        borderRadius: BorderRadius.circular(28),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.tr('player.speed'), style: NovaTypography.textTheme.titleSmall),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final double s in _speeds)
                chip(s == 1 ? context.tr('player.normal') : '${s}x', s == speed, () => onSpeed(s)),
            ],
          ),
          if (heights.isNotEmpty) ...[
            const SizedBox(height: 18),
            Text(context.tr('player.quality'), style: NovaTypography.textTheme.titleSmall),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                chip(context.tr('player.auto'), quality == 0, () => onQuality(0)),
                for (final int h in heights) chip('${h}p', quality == h, () => onQuality(h)),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

typedef _Report = ({int lesson, PlaybackAuthorization auth, int seconds});

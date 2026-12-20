import 'package:flutter/foundation.dart';

import '../core/api/nova_api.dart';

/// `POST /playback-diagnostics` (D-077): why a player left DRM for the
/// clear copy (`clear_fallback`) or which error screen the Student saw
/// (`error_shown`), so the later DRM work knows which devices fail and
/// where; `auto_resume` (owner decision 2026-10-30) traces each automatic
/// resume after a network cut: `scheduled` (attempt, wait), `resumed` (the
/// picture plays again, time since the cut) or `exhausted`. The PC app
/// (2026-11-27) also traces its PlayReady probe ([probeMs]) and what its
/// player page drew after 10 s of playback (frames decoded and dropped,
/// [playedMs]). Fixed codes only — never a URL, token or key id. Best effort:
/// a trace never disturbs playback (web `lib/playback-diagnostics.ts`).
void reportPlaybackDiagnostic(
  NovaApi? api, {
  required String content,
  required int contentId,
  required String event,
  String? reason,
  String? category,
  String? phase,
  int? code,
  int? httpStatus,
  int? attempt,
  int? waitedMs,
  int? playedMs,
  int? framesDecoded,
  int? framesDropped,
  int? probeMs,
  String? robustness,
  bool drm = false,
  bool neutral = true,
  bool clear = false,
}) {
  if (api == null) return;
  final Map<String, Object?> body = <String, Object?>{
    'content': content,
    'content_id': contentId,
    'event': event,
    'reason': reason,
    'category': category,
    'phase': phase,
    // The backend accepts -1..100000 (Media3 codes); AVFoundation's
    // negative codes are left out.
    if (code != null && code >= -1 && code <= 100000) 'code': code,
    if (httpStatus != null && httpStatus > 0) 'http_status': httpStatus,
    'attempt': attempt,
    'waited_ms': waitedMs,
    // Counters a page could not read (-1) are left out.
    if (playedMs != null && playedMs >= 0) 'played_ms': playedMs,
    if (framesDecoded != null && framesDecoded >= 0) 'frames_decoded': framesDecoded,
    if (framesDropped != null && framesDropped >= 0) 'frames_dropped': framesDropped,
    if (probeMs != null && probeMs >= 0) 'probe_ms': probeMs,
    if (drm)
      'drm': switch (defaultTargetPlatform) {
        TargetPlatform.iOS => 'fairplay',
        TargetPlatform.windows => 'playready',
        _ => 'widevine',
      },
    if (drm && robustness != null) 'robustness': robustness,
    'wording': neutral ? 'neutral' : 'protected',
    'delivery': clear ? 'clear' : 'protected',
    'build': 'app-${defaultTargetPlatform.name}',
  }..removeWhere((String _, Object? value) => value == null);
  api.post('/playback-diagnostics', body).catchError((Object _) => <String, dynamic>{});
}

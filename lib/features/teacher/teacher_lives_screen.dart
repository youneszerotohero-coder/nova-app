import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/api/api_error_text.dart';
import '../../core/api/nova_api.dart';
import '../../core/i18n/notification_text.dart';
import '../../core/i18n/nova_strings.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/nova_colors.dart';
import '../../core/widgets/hero_style.dart';
import '../../core/widgets/nova_page_header.dart';
import '../../data/json.dart';
import '../account/dashboard_card.dart';
import '../shell/student_top_bar.dart';

/// D-228 « My Lives » of the Teacher space: the Teacher's own Lives whose home
/// studio is open (`GET /teacher/lives`, D-206: from one hour before the start
/// until the end). The studio runs in the browser (camera and microphone of
/// the website's studio), so « Open the studio » opens it there.
class TeacherLivesScreen extends StatefulWidget {
  const TeacherLivesScreen({super.key, this.openStudio});

  /// Opens the studio link; the browser by default (tests replace it).
  final Future<void> Function(Uri url)? openStudio;

  /// The website's studio of Live [liveId], on the API's own host.
  static Uri studioUrl(int liveId) => Uri.parse(NovaApi.defaultBaseUrl).replace(path: '/live/$liveId', query: null);

  @override
  State<TeacherLivesScreen> createState() => _TeacherLivesScreenState();
}

class _TeacherLivesScreenState extends State<TeacherLivesScreen> {
  bool _loading = true;
  String? _error;
  bool _enabled = false;
  List<_TeacherLive> _lives = const <_TeacherLive>[];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final AppState app = AppScope.of(context);
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Json body = await app.account.teacherLives();
      if (!mounted) return;
      setState(() {
        _enabled = body['home_studio_enabled'] == true;
        _lives = body.list('data').map(_TeacherLive.fromJson).toList();
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = apiErrorText(context, error);
        _loading = false;
      });
    }
  }

  Future<void> _open(_TeacherLive live) async {
    final Uri url = TeacherLivesScreen.studioUrl(live.id);
    final Future<void> Function(Uri url) open =
        widget.openStudio ?? (Uri url) async => launchUrl(url, mode: LaunchMode.externalApplication);
    await open(url);
  }

  @override
  Widget build(BuildContext context) {
    final bool tab = ShellNav.maybeOf(context) != null;
    return Scaffold(
      backgroundColor: NovaColors.paper,
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: EdgeInsets.only(bottom: tab ? 130 : 40 + MediaQuery.paddingOf(context).bottom),
          children: [
            NovaPageHeader(
              kicker: context.tr('teacher.space'),
              title: context.tr('teacher.livesTitle'),
              lead: context.tr('teacher.livesLead'),
            ),
            const SizedBox(height: 20),
            Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 18), child: _body(context)),
          ],
        ),
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (_loading) {
      return const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()));
    }
    if (_error != null) {
      return DashboardCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(_error!, style: heroText(15, color: NovaColors.textMuted)),
            const SizedBox(height: 12),
            NovaButton(label: context.tr('teacher.livesRetry'), icon: Icons.refresh_rounded, onTap: _load),
          ],
        ),
      );
    }
    if (!_enabled || _lives.isEmpty) {
      return DashboardCard(
        child: Text(
          context.tr(_enabled ? 'teacher.livesNone' : 'teacher.livesDisabled'),
          style: heroText(15, color: NovaColors.textMuted),
        ),
      );
    }
    final NovaLang lang = AppScope.of(context).lang;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final _TeacherLive live in _lives)
          Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: DashboardCard(
              kicker: live.status == 'live' ? context.tr('teacher.livesOnAir') : null,
              title: live.title,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (live.units.isNotEmpty) Text(live.units, style: heroLabel(14)),
                  Text(
                    '${live.scheduledAt == null ? '' : formatAlgeriaDateTime(live.scheduledAt!, lang)}'
                    ' · ${context.trf('teacher.livesMinutes', <String, String>{'n': '${live.minutes}'})}',
                    style: heroText(14, color: NovaColors.textMuted),
                  ),
                  const SizedBox(height: 14),
                  NovaButton(
                    label: context.tr('teacher.livesOpen'),
                    icon: Icons.videocam_rounded,
                    expand: true,
                    onTap: () => _open(live),
                  ),
                  const SizedBox(height: 8),
                  Text(context.tr('teacher.livesBrowserHint'), style: heroText(12.5, color: NovaColors.textMuted)),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _TeacherLive {
  const _TeacherLive({
    required this.id,
    required this.title,
    required this.status,
    required this.scheduledAt,
    required this.minutes,
    required this.units,
  });

  factory _TeacherLive.fromJson(Json json) => _TeacherLive(
        id: json.integer('id'),
        title: json.str('title'),
        status: json.str('status'),
        scheduledAt: json.date('scheduled_at'),
        minutes: json.integer('expected_duration_minutes'),
        units: json.list('courses').map((Json course) => course.str('title')).where((String title) => title.isNotEmpty).join(' · '),
      );

  final int id;
  final String title;
  final String status;
  final DateTime? scheduledAt;
  final int minutes;
  final String units;
}

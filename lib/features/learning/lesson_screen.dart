import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/api/api_error_text.dart';
import '../../core/api/api_exception.dart';
import '../../core/desktop/desktop_layout.dart';
import '../../core/files/file_saver.dart';
import '../../core/i18n/nova_strings.dart';
import '../../core/state/app_state.dart';
import '../../core/theme/nova_colors.dart';
import '../../core/theme/nova_dimens.dart';
import '../../core/theme/nova_typography.dart';
import '../../core/utils/player_fullscreen.dart';
import '../../core/widgets/hero_style.dart';
import '../../core/widgets/motion.dart';
import '../../core/widgets/nova_toast.dart';
import '../../core/widgets/pressable_scale.dart';
import '../../data/json.dart';
import '../../data/models.dart';
import '../../data/playback_models.dart';
import '../player/lesson_player.dart';
import '../shell/student_top_bar.dart';
import 'lesson_pdf_screen.dart';
import 'quiz_runner.dart';

/// One Lesson on one page (D-132), for Students who need the path spelled
/// out: 1. its video, 2. its PDF, 3. its quiz, each with a plain sentence of
/// what to do, the three steps ticked as they are done, then the previous or
/// next Lesson. A past Live is a Lesson like the others ("Recorded during the
/// live class"). Progress, completion and quiz grading stay the server's.
class LessonScreen extends StatefulWidget {
  const LessonScreen({super.key, required this.course, required this.index});

  /// Shared with the Unit page, which shows the progress made here.
  final ValueNotifier<Course> course;
  final int index;

  @override
  State<LessonScreen> createState() => _LessonScreenState();
}

class _LessonScreenState extends State<LessonScreen> {
  late int _index = widget.index;
  bool _fullscreen = false;

  /// Keeps the one player (and its native surface) alive when it moves
  /// between the inline and fullscreen layouts.
  final GlobalKey _playerKey = GlobalKey();
  final GlobalKey _videoKey = GlobalKey();
  final GlobalKey _pdfKey = GlobalKey();
  final GlobalKey _quizKey = GlobalKey();
  final ScrollController _scroll = ScrollController();

  /// D-193: the PC layout's side column (PDFs, quiz, previous/next).
  final ScrollController _sideScroll = ScrollController();

  /// D-193: the PC app shows the Lesson in two columns from this width.
  static const double _desktopTwoColumnsWidth = 1100;
  static const double _desktopSideWidth = 400;

  /// The top bar, the heading, the steps and the video block's own lines.
  static const double _desktopChromeHeight = 380;

  /// PDFs opened during this visit (the server does not record reading), as
  /// `lessonId:pdfId` (`lessonId:` alone before the Lesson's list is known).
  final Set<String> _pdfOpened = <String>{};

  /// D-142: each Lesson's PDFs in the Admin's order, once loaded.
  final Map<int, List<LessonPdf>> _pdfs = <int, List<LessonPdf>>{};

  /// The PDF whose stamped copy is being downloaded (owner decision 2026-10-29).
  int? _downloading;

  /// The Student's attempts at this Lesson's quiz (best score, next try).
  QuizAttempts? _attempts;
  bool _quizLoading = false;

  Course get _course => widget.course.value;
  Lesson get _lesson => _course.lessons[_index];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _loadQuiz();
      _loadPdfs();
    });
  }

  @override
  void dispose() {
    if (_fullscreen) exitPlayerFullscreen();
    _scroll.dispose();
    _sideScroll.dispose();
    super.dispose();
  }

  Future<void> _loadQuiz() async {
    final AppState app = AppScope.of(context);
    final Lesson lesson = _lesson;
    setState(() => _attempts = null);
    if (!lesson.hasQuiz || app.api == null) return;
    setState(() => _quizLoading = true);
    try {
      final (StudentQuiz _, QuizAttempts attempts) = await app.learning.quiz(lesson.id);
      if (mounted && _lesson.id == lesson.id) setState(() => _attempts = attempts);
    } on ApiException {
      // The button still opens the quiz, which explains a refusal.
    } finally {
      if (mounted) setState(() => _quizLoading = false);
    }
  }

  Future<void> _loadPdfs() async {
    final AppState app = AppScope.of(context);
    final Lesson lesson = _lesson;
    if (!lesson.hasPdf || app.learning.api == null || _pdfs.containsKey(lesson.id)) return;
    try {
      final List<LessonPdf> pdfs = await app.learning.lessonPdfs(lesson.id);
      if (mounted && pdfs.isNotEmpty) setState(() => _pdfs[lesson.id] = pdfs);
    } on ApiException {
      // One card still opens the Lesson's first PDF.
    }
  }

  void _go(int index) {
    if (index < 0 || index >= _course.lessons.length || index == _index) return;
    setState(() => _index = index);
    for (final ScrollController scroll in <ScrollController>[_scroll, _sideScroll]) {
      if (scroll.hasClients) scroll.jumpTo(0);
    }
    _loadQuiz();
    _loadPdfs();
  }

  /// A saved progress report: update the lesson, and when it completes
  /// reload the Course so the Unit's progress follows.
  Future<void> _onProgress(Json row) async {
    final int lessonId = row.integer('lesson_id');
    final bool completed = row.flag('completed');
    final bool wasComplete = _course.lessons.any((Lesson l) => l.id == lessonId && l.completed);
    widget.course.value = _course.copyWith(lessons: <Lesson>[
      for (final Lesson lesson in _course.lessons)
        lesson.id == lessonId
            ? lesson.withProgress(<String, dynamic>{
                'video_progress_percent': row['video_progress_percent'],
                'resume_position_seconds': row['resume_position_seconds'],
                'unlocked': true,
                'has_quiz': lesson.hasQuiz,
                'quiz_required': lesson.quizRequired,
                'has_pdf': lesson.hasPdf,
                'pdf_count': lesson.pdfCount,
                'from_live': lesson.fromLive,
                'completed': completed,
              })
            : lesson,
    ]);
    if (mounted) setState(() {});
    if (completed && !wasComplete) await _refreshCourse();
  }

  Future<void> _refreshCourse() async {
    // The last report of a Lesson may arrive after the page has closed.
    final AppState app = mounted ? AppScope.of(context) : AppState.instance;
    try {
      widget.course.value = await app.learning.courseWithProgress(_course);
      if (mounted) setState(() {});
      app.learning.load();
    } on ApiException {
      // The next manual refresh picks it up.
    }
  }

  Future<void> _setFullscreen(bool value) async {
    setState(() => _fullscreen = value);
    await (value ? enterPlayerFullscreen() : exitPlayerFullscreen());
  }

  Future<void> _openPdf(LessonPdf? pdf) async {
    setState(() => _pdfOpened.add('${_lesson.id}:${pdf?.id ?? ''}'));
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => LessonPdfScreen(lesson: _lesson, pdf: pdf)));
  }

  /// Owner decision 2026-10-29: the copy stamped with the Student's name,
  /// phone and the date, saved then handed to the system share sheet (PC app:
  /// saved in Downloads and opened).
  Future<void> _downloadPdf(LessonPdf pdf, BuildContext button) async {
    final AppState app = AppScope.of(context);
    final Lesson lesson = _lesson;
    final RenderBox? box = button.findRenderObject() as RenderBox?;
    final Rect? origin = box == null || !box.hasSize ? null : box.localToGlobal(Offset.zero) & box.size;
    setState(() => _downloading = pdf.id);
    try {
      final LessonPdfDownload download = await app.learning.downloadLessonPdf(lesson, pdf);
      _setDownloadsLeft(lesson.id, pdf.id, download.remaining ?? ((pdf.downloadsRemaining ?? 1) - 1).clamp(0, pdf.downloadLimit));
      final String? savedPath = await FileSaver.factory().save(download.fileName, download.bytes, origin: origin);
      if (savedPath != null && mounted) {
        novaToast(context, context.trf('lesson.pdfSavedInDownloads', <String, String>{'name': download.fileName}), icon: Icons.download_done_rounded);
      }
    } on ApiException catch (error) {
      if (error.code == 'PDF_DOWNLOAD_LIMIT_REACHED') _setDownloadsLeft(lesson.id, pdf.id, 0);
      if (mounted) novaToast(context, apiErrorText(context, error), icon: Icons.error_outline_rounded);
    } on Exception {
      if (mounted) novaToast(context, context.tr(isDesktopApp ? 'lesson.pdfSaveFailedPc' : 'lesson.pdfSaveFailed'), icon: Icons.error_outline_rounded);
    } finally {
      if (mounted) setState(() => _downloading = null);
    }
  }

  void _setDownloadsLeft(int lessonId, int pdfId, int remaining) {
    final List<LessonPdf>? pdfs = _pdfs[lessonId];
    if (pdfs == null || !mounted) return;
    setState(() => _pdfs[lessonId] = <LessonPdf>[
          for (final LessonPdf pdf in pdfs) pdf.id == pdfId && pdf.downloadable ? pdf.withDownloadsRemaining(remaining) : pdf,
        ]);
  }

  /// The first PDF opened before the list was known counts as that PDF.
  bool _isPdfOpened(Lesson lesson, List<LessonPdf?> pdfs, LessonPdf? pdf) =>
      _pdfOpened.contains('${lesson.id}:${pdf?.id ?? ''}') ||
      (pdf != null && pdfs.first?.id == pdf.id && _pdfOpened.contains('${lesson.id}:'));

  /// Open, and when the Admin allows it (owner decision 2026-10-29) download.
  Widget _pdfButtons(LessonPdf? pdf) {
    final NovaButton open = NovaButton(
      label: context.tr('lesson.openPdf'),
      variant: NovaButtonVariant.soft,
      chipIcon: Icons.description_outlined,
      expand: true,
      onTap: () => _openPdf(pdf),
    );
    if (pdf == null || !pdf.downloadable) return open;
    final bool left = (pdf.downloadsRemaining ?? 0) > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        open,
        const SizedBox(height: 8),
        Builder(
          builder: (BuildContext button) => NovaButton(
            label: context.tr('lesson.downloadPdf'),
            variant: NovaButtonVariant.ghost,
            chipIcon: Icons.download_rounded,
            expand: true,
            loading: _downloading == pdf.id,
            onTap: left && (_downloading == null || _downloading == pdf.id) ? () => _downloadPdf(pdf, button) : null,
          ),
        ),
      ],
    );
  }

  String _downloadsLeftText(LessonPdf pdf) {
    final int left = pdf.downloadsRemaining ?? 0;
    return left > 0
        ? context.trf('lesson.pdfDownloadsLeft', <String, String>{'count': '$left', 'limit': '${pdf.downloadLimit}'})
        : context.trf('lesson.pdfDownloadsNone', <String, String>{'limit': '${pdf.downloadLimit}'});
  }

  Future<void> _openQuiz() async {
    await openLessonQuiz(context, _lesson, onPassed: _refreshCourse);
    if (mounted) _loadQuiz();
  }

  void _scrollTo(GlobalKey key) {
    final BuildContext? target = key.currentContext;
    if (target != null) {
      Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 420), curve: Curves.easeOutCubic, alignment: 0.05);
    }
  }

  Widget _player() => LessonPlayer(
        key: _playerKey,
        course: _course,
        lesson: _lesson,
        onProgress: _onProgress,
        fullscreen: _fullscreen,
        onToggleFullscreen: () => _setFullscreen(!_fullscreen),
      );

  @override
  Widget build(BuildContext context) {
    if (_fullscreen) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (bool didPop, Object? _) {
          if (!didPop) _setFullscreen(false);
        },
        child: Scaffold(backgroundColor: Colors.black, body: SizedBox.expand(child: _player())),
      );
    }

    final Lesson lesson = _lesson;
    final List<Lesson> lessons = _course.lessons;
    final bool videoDone = lesson.completed || lesson.watched >= 90;
    final bool quizPassed = (_attempts?.passed ?? lesson.quiz?.passed ?? false) || (lesson.completed && lesson.quizRequired);
    // D-142: every PDF in order; until the list is known, one card (null) opens the first PDF.
    final List<LessonPdf?> pdfs = _pdfs[lesson.id] ?? (lesson.hasPdf ? <LessonPdf?>[null] : <LessonPdf?>[]);
    final bool allPdfsOpened = pdfs.isNotEmpty && pdfs.every((LessonPdf? pdf) => _isPdfOpened(lesson, pdfs, pdf));
    final List<({String label, _Step state, GlobalKey key})> steps = [
      (label: context.tr('lesson.stepVideo'), state: videoDone ? _Step.done : _Step.todo, key: _videoKey),
      (label: context.tr('lesson.stepPdf'), state: !lesson.hasPdf ? _Step.none : allPdfsOpened ? _Step.done : _Step.todo, key: _pdfKey),
      (label: context.tr('lesson.stepQuiz'), state: !lesson.hasQuiz ? _Step.none : quizPassed ? _Step.done : _Step.todo, key: _quizKey),
    ];

    final Widget topBar = StudentTopBar(
      showBack: true,
      trailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(color: NovaColors.accent, borderRadius: BorderRadius.circular(100)),
        child: Text(
          context.trf('learn.lessonOf', {'i': '${_index + 1}', 'n': '${lessons.length}'}),
          style: NovaTypography.textTheme.labelLarge!.copyWith(color: Colors.white),
        ),
      ),
    );
    final Widget heading = Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(lesson.title, style: NovaTypography.textTheme.displaySmall!.copyWith(fontSize: 25)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              HeroChip(
                icon: Icons.schedule_rounded,
                label: lesson.minutes > 0 ? context.trf('unit.minutes', {'n': '${lesson.minutes}'}) : context.tr('lesson.durationPending'),
              ),
              if (lesson.fromLive)
                HeroChip(icon: Icons.sensors_rounded, label: context.tr('lesson.fromLive'), color: const Color(0xFF2F86DA), background: const Color(0x2E4FACF0)),
              if (lesson.completed)
                HeroChip(icon: Icons.check_circle_outline_rounded, label: context.tr('lesson.completed'), color: NovaColors.onlineGreen, background: NovaColors.onlineGreen.withValues(alpha: 0.14)),
            ],
          ),
          if (lesson.description.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(lesson.description, style: NovaTypography.muted(NovaTypography.textTheme.bodyMedium!)),
          ],
          const SizedBox(height: 14),
          _StepsBar(steps: steps, onTap: _scrollTo),
        ],
      ),
    );
    final bool twoColumns = desktopLayoutOf(context) && MediaQuery.sizeOf(context).width >= _desktopTwoColumnsWidth;
    // 1. The video meets the screen edges, as on YouTube.
    final Widget videoBlock = Container(
      key: _videoKey,
      padding: const EdgeInsets.only(top: 14, bottom: 14),
      color: NovaColors.paperCard,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _BlockTitle(number: 1, text: context.tr('lesson.blockVideo')),
          ),
          const SizedBox(height: 12),
          if (twoColumns)
            // D-193: as large as the window allows with the heading above it,
            // so the whole video is on screen without scrolling.
            Center(
              child: SizedBox(
                width: math.max(480, (MediaQuery.sizeOf(context).height - _desktopChromeHeight) * 16 / 9),
                child: _player(),
              ),
            )
          else
            _player(),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                if (videoDone) ...[
                  Icon(Icons.check_circle_outline_rounded, size: 18, color: NovaColors.onlineGreen),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    videoDone
                        ? context.tr('lesson.videoDone')
                        : lesson.watched > 0
                            ? context.trf('lesson.videoProgress', {'n': '${lesson.watched}'})
                            : context.tr('lesson.videoHint'),
                    style: NovaTypography.textTheme.bodyMedium!.copyWith(fontWeight: FontWeight.w600, color: NovaColors.textStrong.withValues(alpha: 0.8)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    final Widget pdfBlock = // 2. The PDFs (D-142: one card each, in the Admin's order).
    _Block(
      key: _pdfKey,
      number: 2,
      title: context.tr(pdfs.length > 1 ? 'lesson.blockPdfs' : 'lesson.blockPdf'),
      empty: !lesson.hasPdf,
      child: !lesson.hasPdf
          ? _EmptyLine(context.tr('lesson.noPdf'))
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (int i = 0; i < pdfs.length; i++) ...[
                  if (i > 0) ...[
                    const SizedBox(height: 14),
                    Divider(height: 1, color: NovaColors.borderOnLight),
                    const SizedBox(height: 14),
                  ],
                  _Tool(
                    icon: Icons.description_outlined,
                    number: pdfs.length > 1 ? i + 1 : null,
                    iconColor: NovaColors.heartRed,
                    iconBackground: NovaColors.heartRed.withValues(alpha: 0.1),
                    title: pdfs[i]?.title ?? context.tr('lesson.pdfTitle'),
                    text: _isPdfOpened(lesson, pdfs, pdfs[i]) ? context.tr('lesson.pdfOpened') : context.tr('lesson.pdfText'),
                    note: pdfs[i]?.downloadsRemaining == null ? null : _downloadsLeftText(pdfs[i]!),
                    button: _pdfButtons(pdfs[i]),
                  ),
                ],
              ],
            ),
    );
    final Widget quizBlock = // 3. The quiz.
    _Block(
      key: _quizKey,
      number: 3,
      title: context.tr('lesson.blockQuiz'),
      empty: !lesson.hasQuiz,
      child: !lesson.hasQuiz ? _EmptyLine(context.tr('lesson.noQuiz')) : _quizTool(lesson, quizPassed),
    );
    final Widget navButtons = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          Expanded(
            child: NovaButton(
              label: context.tr('lesson.previous'),
              variant: NovaButtonVariant.ghost,
              icon: Icons.arrow_back_rounded,
              expand: true,
              onTap: _index > 0 ? () => _go(_index - 1) : null,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _index < lessons.length - 1
                ? NovaButton(
                    label: context.tr('lesson.next'),
                    chipIcon: Icons.arrow_forward_rounded,
                    expand: true,
                    onTap: () => _go(_index + 1),
                  )
                : NovaButton(
                    label: context.tr('lesson.allLessons'),
                    chipIcon: Icons.format_list_bulleted_rounded,
                    expand: true,
                    onTap: () => Navigator.of(context).maybePop(),
                  ),
          ),
        ],
      ),
    );

    // D-193, PC app: the website's desktop Lesson page (`.lessonPageLayout`,
    // a main column and a side column): the video stays put while the side
    // column (PDFs, quiz, previous/next) scrolls, sized to fit the window.
    // The PC video lives in a native window behind the app: a video that
    // never moves on scroll keeps scrolling smooth.
    if (twoColumns) {
      return Scaffold(
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            topBar,
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: ListView(
                      controller: _scroll,
                      padding: const EdgeInsets.only(bottom: 24),
                      children: [heading, const SizedBox(height: 14), videoBlock],
                    ),
                  ),
                  SizedBox(
                    width: _desktopSideWidth,
                    child: ListView(
                      controller: _sideScroll,
                      padding: const EdgeInsetsDirectional.only(top: 4, end: 6, bottom: 24),
                      children: [pdfBlock, const SizedBox(height: 14), quizBlock, const SizedBox(height: 18), navButtons],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      body: ListView(
        controller: _scroll,
        padding: const EdgeInsets.only(bottom: 36),
        children: [
          topBar,
          heading,
          const SizedBox(height: 14),
          videoBlock,
          const SizedBox(height: 14),
          pdfBlock,
          const SizedBox(height: 14),
          quizBlock,
          const SizedBox(height: 18),
          navButtons,
        ],
      ),
    );
  }

  Widget _quizTool(Lesson lesson, bool passed) {
    final QuizAttempts? attempts = _attempts;
    final bool waiting = attempts != null && !attempts.canStart;
    final int? best = attempts?.bestScore ?? (lesson.quiz != null && lesson.quiz!.attemptsUsed > 0 ? lesson.quiz!.bestScore : null);
    final String hint = _quizLoading
        ? context.tr('lesson.quizLoading')
        : waiting && attempts.retryAt != null
            ? context.trf('lesson.quizRetryAt', {'date': shortDate(attempts.retryAt)})
            : best != null
                ? context.trf('lesson.bestScore', {'n': '$best'})
                : lesson.quizRequired
                    ? context.tr('lesson.quizRequired')
                    : context.tr('lesson.quizFree');
    return _Tool(
      icon: passed ? Icons.emoji_events_outlined : Icons.help_outline_rounded,
      iconColor: passed ? NovaColors.onlineGreen : NovaColors.badgeOrange,
      iconBackground: passed ? NovaColors.onlineGreen.withValues(alpha: 0.14) : NovaColors.yellow.withValues(alpha: 0.3),
      title: passed ? context.tr('lesson.quizPassed') : context.tr('lesson.quizTitle'),
      text: hint,
      button: NovaButton(
        label: passed || best != null ? context.tr('lesson.quizRetake') : context.tr('lesson.quizStart'),
        variant: passed ? NovaButtonVariant.ghost : NovaButtonVariant.yellow,
        chipIcon: Icons.play_arrow_rounded,
        expand: true,
        onTap: waiting ? null : _openQuiz,
      ),
    );
  }
}

enum _Step { done, todo, none }

/// `.lessonSteps`: Video / PDF / Quiz, ticked as they are done; a tap goes there.
class _StepsBar extends StatelessWidget {
  const _StepsBar({required this.steps, required this.onTap});

  final List<({String label, _Step state, GlobalKey key})> steps;
  final ValueChanged<GlobalKey> onTap;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: NovaColors.paperCard,
        borderRadius: BorderRadius.circular(NovaDimens.radiusTile),
        border: Border.all(color: NovaColors.borderOnLight),
        boxShadow: NovaDimens.shadowCard,
      ),
      child: Row(
        children: [
          for (int i = 0; i < steps.length; i++)
            Expanded(
              child: PressableScale(
                onTap: steps[i].state == _Step.none ? null : () => onTap(steps[i].key),
                semanticLabel: steps[i].label,
                child: Opacity(
                  opacity: steps[i].state == _Step.none ? 0.5 : 1,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Column(
                      children: [
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 400),
                          transitionBuilder: (Widget child, Animation<double> a) => ScaleTransition(
                            scale: CurvedAnimation(parent: a, curve: Curves.elasticOut),
                            child: child,
                          ),
                          child: Container(
                            key: ValueKey<_Step>(steps[i].state),
                            width: 34,
                            height: 34,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: switch (steps[i].state) {
                                _Step.done => NovaColors.onlineGreen,
                                _Step.todo => NovaColors.yellow,
                                _Step.none => NovaColors.accentMist,
                              },
                              borderRadius: BorderRadius.circular(11),
                            ),
                            child: steps[i].state == _Step.done
                                ? const Icon(Icons.check_rounded, size: 20, color: Colors.white)
                                : Text(
                                    '${i + 1}',
                                    style: NovaTypography.textTheme.titleMedium!.copyWith(
                                      color: steps[i].state == _Step.todo ? NovaColors.yellowInk : NovaColors.accent,
                                    ),
                                  ),
                          ),
                        ),
                        const SizedBox(height: 5),
                        Text(steps[i].label, style: NovaTypography.textTheme.labelLarge),
                        Text(
                          switch (steps[i].state) {
                            _Step.done => context.tr('lesson.stepDone'),
                            _Step.todo => context.tr('lesson.stepTodo'),
                            _Step.none => context.tr('lesson.stepNone'),
                          },
                          style: NovaTypography.textTheme.labelSmall!.copyWith(
                            color: steps[i].state == _Step.done ? NovaColors.onlineGreen : NovaColors.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _BlockTitle extends StatelessWidget {
  const _BlockTitle({required this.number, required this.text, this.muted = false});

  final int number;
  final String text;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: muted ? NovaColors.textStrong.withValues(alpha: 0.18) : NovaColors.accent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Text('$number', style: NovaTypography.textTheme.titleMedium!.copyWith(color: Colors.white)),
        ),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: NovaTypography.textTheme.headlineSmall)),
      ],
    );
  }
}

class _Block extends StatelessWidget {
  const _Block({super.key, required this.number, required this.title, required this.child, this.empty = false});

  final int number;
  final String title;
  final Widget child;
  final bool empty;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Entrance(
        delay: Duration(milliseconds: 80 * number),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: NovaColors.paperCard,
            borderRadius: BorderRadius.circular(NovaDimens.radiusTile),
            border: Border.all(color: NovaColors.borderOnLight),
            boxShadow: NovaDimens.shadowCard,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _BlockTitle(number: number, text: title, muted: empty),
              const SizedBox(height: 12),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

class _Tool extends StatelessWidget {
  const _Tool({
    required this.icon,
    required this.iconColor,
    required this.iconBackground,
    required this.title,
    required this.text,
    required this.button,
    this.number,
    this.note,
  });

  final IconData icon;

  /// A second, quieter line (the stamped downloads left).
  final String? note;

  /// Shown in place of the icon (a Lesson's PDFs are numbered, D-142).
  final int? number;
  final Color iconColor;
  final Color iconBackground;
  final String title;
  final String text;
  final Widget button;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 52,
              height: 52,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: iconBackground, borderRadius: BorderRadius.circular(16)),
              child: number == null
                  ? Icon(icon, size: 26, color: iconColor)
                  : Text(
                      '$number',
                      style: NovaTypography.textTheme.titleMedium!.copyWith(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        color: iconColor,
                        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: NovaTypography.textTheme.titleMedium!.copyWith(fontSize: 17)),
                  const SizedBox(height: 3),
                  Text(text, style: NovaTypography.muted(NovaTypography.textTheme.bodyMedium!)),
                  if (note != null) ...[
                    const SizedBox(height: 3),
                    Text(note!, style: NovaTypography.muted(NovaTypography.textTheme.bodySmall!)),
                  ],
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        button,
      ],
    );
  }
}

class _EmptyLine extends StatelessWidget {
  const _EmptyLine(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(color: NovaColors.paperRaised, borderRadius: BorderRadius.circular(12)),
      child: Text(text, style: NovaTypography.muted(NovaTypography.textTheme.bodyMedium!).copyWith(fontWeight: FontWeight.w600)),
    );
  }
}

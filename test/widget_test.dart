import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/engine.dart';
import 'package:mobile/models.dart';
import 'package:mobile/nis_client.dart';
import 'package:mobile/nis_scanner.dart';
import 'package:mobile/scan_batch.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('summary distinguishes absences and displays server timestamps', (
    tester,
  ) async {
    final group = ScanProgress.fromJson({
      'exam': 'НИШ тест',
      'group': '6А',
      'scope': '1:6',
      'current_section': 1,
      'fetched_at': '2026-12-24T18:05:01+05:00',
      'sections': [
        {
          'section': 1,
          'accepted': 26,
          'expected': 27,
          'absent': 1,
          'missing': 1,
          'updated_at': '2026-12-24T18:04:09+05:00',
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        home: ScanBatchSummary(
          saved: 26,
          review: 0,
          classes: [group],
          stale: true,
        ),
      ),
    );
    expect(
      find.textContaining(
        '26/27 қабылданды · 1 оқушы қатыспады · 1 парақ жетіспейді',
      ),
      findsOneWidget,
    );
    expect(find.text('Соңғы өзгеріс · 24.12.2026 18:04:09'), findsOneWidget);
    expect(
      find.text('Санақ алынған уақыт · 24.12.2026 18:05:01'),
      findsOneWidget,
    );
  });

  testWidgets('summary opens a failed scan and removes it after correction', (
    tester,
  ) async {
    final totals = ScanBatchTotals();
    final failed = ScanStatus.fromJson({
      'state': 'unmatched',
      'message': 'QR оқылмады.',
      'needs_review': true,
      'can_rescan': true,
    });
    totals.add(failed, capture: 'page', receipt: 'failed-photo');
    ScanIssue? opened;
    Future<void> showSummary() => tester.pumpWidget(
      MaterialApp(
        home: ScanBatchSummary(
          saved: totals.saved,
          review: totals.review,
          classes: totals.classes,
          issues: totals.issues,
          onRetry: (value) => opened = value,
        ),
      ),
    );
    await showSummary();
    expect(find.text('QR оқылмады.'), findsOneWidget);
    await tester.tap(find.text('Осы парақты қайта сканерлеу'));
    expect(opened?.capture, 'page');
    expect(opened?.retryOf, 'failed-photo');

    totals.add(
      ScanStatus.fromJson({
        'state': 'scored',
        'registered': true,
        'result_id': 5,
      }),
      capture: opened!.capture,
      receipt: 'corrected-photo',
    );
    await showSummary();
    expect(find.text('QR оқылмады.'), findsNothing);
    expect(
      find.text('1 парақ сақталды · 0 парақ тексеруді қажет етеді'),
      findsOneWidget,
    );
  });

  test('shared refresh only updates the same class and latest receipt', () {
    final totals = ScanBatchTotals();
    Map<String, Object?> progress(int accepted, {String scope = '1:6'}) => {
      'exam': 'НИШ тест',
      'group': '6А',
      'scope': scope,
      'current_section': 1,
      'sections': [
        {
          'section': 1,
          'accepted': accepted,
          'expected': 28,
          'missing': 28 - accepted,
        },
      ],
    };
    totals.add(
      ScanStatus.fromJson({'state': 'saved', 'progress': progress(20)}),
      capture: 'first',
      receipt: 'old',
    );
    totals.add(
      ScanStatus.fromJson({'state': 'saved', 'progress': progress(21)}),
      capture: 'second',
      receipt: 'new',
    );
    expect(
      totals.updateProgress('1:6', 'old', ScanProgress.fromJson(progress(20))),
      isFalse,
    );
    expect(
      totals.updateProgress(
        '1:6',
        'new',
        ScanProgress.fromJson(progress(22, scope: '1:7')),
      ),
      isFalse,
    );
    expect(
      totals.updateProgress('1:6', 'new', ScanProgress.fromJson(progress(22))),
      isTrue,
    );
    expect(totals.classes.single.sections.single.accepted, 22);
    expect(totals.saved, 2);
  });

  test(
    'rescanning replaces the pending entry and counts one registered result',
    () {
      final totals = ScanBatchTotals();
      final unread = ScanStatus.fromJson({
        'state': 'unmatched',
        'needs_review': true,
        'can_rescan': true,
      });
      totals.add(unread, capture: 'page');
      totals.add(unread, capture: 'page');
      expect([totals.saved, totals.review], [0, 1]);
      final saved = ScanStatus.fromJson({
        'state': 'scored',
        'registered': true,
        'result_id': 53,
      });
      totals.add(saved, capture: 'page');
      totals.add(saved, capture: 'same-result');
      totals.add(
        ScanStatus.fromJson({
          'state': 'scored',
          'result_id': 53,
          'duplicate': true,
        }),
        capture: 'duplicate-photo',
      );
      expect([totals.saved, totals.review], [1, 0]);
    },
  );

  testWidgets(
    'batch summary lists acceptance, missing pages and review by section',
    (tester) async {
      final group = ScanProgress.fromJson({
        'exam': 'НИШ тест',
        'group': '6А',
        'scope': '1:6',
        'current_section': 1,
        'sections': [
          {
            'section': 1,
            'accepted': 26,
            'expected': 28,
            'missing': 2,
            'review': 3,
          },
          {
            'section': 2,
            'accepted': 23,
            'expected': 28,
            'missing': 5,
            'review': 1,
          },
        ],
      });
      await tester.pumpWidget(
        MaterialApp(
          home: ScanBatchSummary(saved: 12, review: 2, classes: [group]),
        ),
      );
      expect(find.text('Топтама қорытындысы'), findsOneWidget);
      expect(
        find.text(
          '6А · 1-бөлім · 26/28 қабылданды · 2 парақ жетіспейді · 3 тексеру қажет',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          '6А · 2-бөлім · 23/28 қабылданды · 5 парақ жетіспейді · 1 тексеру қажет',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets('scanner shows test and separate counts for each section', (
    tester,
  ) async {
    final result = ScanStatus.fromJson({
      'state': 'saved',
      'progress': {
        'exam': 'НИШ тест',
        'group': '6А',
        'current_section': 2,
        'sections': [
          {'section': 1, 'accepted': 26, 'expected': 28, 'missing': 2},
          {'section': 2, 'accepted': 24, 'expected': 28, 'missing': 4},
        ],
      },
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ScanProgressCard(progress: result.progress!)),
      ),
    );
    expect(find.text('НИШ тест'), findsOneWidget);
    expect(
      find.text('6А · 1-бөлім · 26/28 қабылданды · 2 парақ жетіспейді'),
      findsOneWidget,
    );
    final second = tester.widget<Text>(
      find.text('6А · 2-бөлім · 24/28 қабылданды · 4 парақ жетіспейді'),
    );
    expect(second.style?.fontWeight, FontWeight.w700);
    expect(ScanStatus.fromJson({'state': 'unmatched'}).progress, isNull);
  });

  test(
    'next page waits for removal, a server result, and five visible seconds',
    () {
      final turn = PageTurn();
      const two = Duration(seconds: 2);
      const four = Duration(seconds: 4);
      expect(turn.ready(two, resultShown: true), isFalse);
      for (var i = 0; i < 3; i++) {
        expect(turn.observe(pageMissing: true), isFalse);
      }
      turn.observe(pageMissing: false);
      for (var i = 0; i < 3; i++) {
        expect(turn.observe(pageMissing: true), isFalse);
      }
      expect(turn.observe(pageMissing: true), isTrue);
      expect(turn.ready(four, resultShown: false), isFalse);
      expect(turn.ready(four, resultShown: true), isFalse);
      turn.observe(pageMissing: false);
      expect(
        turn.ready(const Duration(milliseconds: 8999), resultShown: true),
        isFalse,
      );
      expect(turn.ready(const Duration(seconds: 9), resultShown: true), isTrue);
      turn.reset();
      expect(
        turn.ready(const Duration(seconds: 20), resultShown: true),
        isFalse,
      );
    },
  );

  test(
    'batch counts saved and review outcomes and excludes duplicate scans',
    () {
      final totals = ScanBatchTotals();
      totals.add(ScanStatus.fromJson({'state': 'processing'}));
      totals.add(ScanStatus.fromJson({'state': 'saved', 'registered': true}));
      totals.add(
        ScanStatus.fromJson({
          'state': 'scored',
          'registered': true,
          'needs_review': true,
        }),
      );
      totals.add(
        ScanStatus.fromJson({
          'state': 'unmatched',
          'registered': false,
          'needs_review': true,
        }),
      );
      totals.add(
        ScanStatus.fromJson({
          'state': 'scored',
          'duplicate': true,
          'registered': true,
          'needs_review': true,
        }),
      );
      totals.add(
        ScanStatus.fromJson({
          'state': 'unmatched',
          'message': 'Қайталанған файл.',
        }),
      );
      expect([totals.saved, totals.review], [2, 2]);
      totals.clear();
      expect([totals.saved, totals.review], [0, 0]);
    },
  );

  test('scan status distinguishes a preliminary grade from a saved scan', () {
    final result = ScanStatus.fromJson({
      'state': 'scored',
      'correct': 47,
      'questions': 60,
      'score': '470.00',
      'maximum': '600.00',
      'preliminary': true,
      'review': 'Күмәнді жауаптар бар · 2 жауап',
    });
    expect(result.preliminary, isTrue);
    expect([result.correct, result.questions], [47, 60]);
    expect(result.score, '470.00');
    final saved = ScanStatus.fromJson({'state': 'saved'});
    expect(saved.processing, isFalse);
    expect(saved.preliminary, isFalse);
    expect(saved.score, isNull);
    expect(ScanStatus.fromJson({'state': 'processing'}).processing, isTrue);
  });

  test(
    'all built-in geometries fit their declared page and answer format',
    () async {
      for (final count in [20, 40, 50, 60, 80, 100]) {
        for (final suffix in ['', '-abcde']) {
          final template = SheetTemplate.decode(
            await rootBundle.loadString(
              'assets/templates/mobile-$count$suffix.json',
            ),
          );
          expect(template.rows.length, count);
          expect(template.options, suffix.isEmpty ? 4 : 5);
          expect(
            template.geometry(count).length,
            15 + count * template.options * 4,
          );
        }
      }
      for (final suffix in ['kz', 'ru', 'day1']) {
        final template = SheetTemplate.decode(
          await rootBundle.loadString('assets/templates/nis-$suffix.json'),
        );
        expect(template.rows.length, suffix == 'day1' ? 120 : 60);
        expect(
          template.geometry(template.rows.length).length,
          15 + template.rows.length * 16,
        );
        expect(template.mustReadQr, isTrue);
      }
    },
  );

  test(
    'opaque NISOMR sheet tokens are canonical, and teacher keys are distinct',
    () {
      expect(
        legacySheetToken('BOMR1:0123456789abcdef0123456789aBcDeF'),
        '0123456789abcdef0123456789abcdef',
      );
      expect(legacySheetToken('BOMRKEY1:1234'), isNull);
      expect(legacySheetToken('BOMR1:1234'), isNull);
    },
  );

  test('weighted scores retain unresolved answers; no key means no score', () {
    Exam exam(List<int?> key) => Exam(
      templateId: 'test',
      title: 'Test',
      date: '2026-01-01',
      group: '',
      variant: '1',
      key: key,
      points: [2, 3, 4, 1],
    );
    final score = Score(exam([0, 1, 1, 0]), [0, 0, multiple, blank]);
    expect(score.earned, 2);
    expect(score.maximum, 10);
    expect(score.percent, 20);
    expect(
      [score.correct, score.wrong, score.review, score.empty],
      [1, 1, 1, 1],
    );
    expect(
      Score(exam([null, null, null, null]), [0, 0, multiple, blank]).earned,
      isNull,
    );
  });

  test(
    'consensus restarts after motion, changed answer, or a low quality frame',
    () {
      final state = StableFrames();
      FrameReading frame({double x = .2, int answer = 0, int quality = 0}) =>
          FrameReading(quality, 'qr', false, [Offset(x, .2)], [answer], []);
      expect(state.add(frame()), isFalse);
      expect(state.add(frame()), isFalse);
      expect(state.add(frame(x: .4)), isFalse);
      expect(state.add(frame(x: .4)), isFalse);
      expect(state.add(frame(x: .4, answer: 1)), isFalse);
      expect(state.add(frame(x: .4, answer: 1)), isFalse);
      expect(state.add(frame(quality: 2)), isFalse);
      expect(state.add(frame()), isFalse);
      expect(state.add(frame()), isFalse);
      expect(state.add(frame()), isTrue);
    },
  );

  test(
    'still-to-preview transformation preserves four fiducials and perspective',
    () {
      const source = [
        Offset(.1, .1),
        Offset(.9, .1),
        Offset(.1, .9),
        Offset(.9, .9),
      ];
      const target = [
        Offset(.2, .15),
        Offset(.8, .2),
        Offset(.13, .88),
        Offset(.91, .93),
      ];
      final map = QuadProjection.between(source, target)!;
      final inverse = QuadProjection.between(target, source)!;
      for (var i = 0; i < 4; i++) {
        expect((map.map(source[i]) - target[i]).distance, lessThan(1e-10));
      }
      const bubble = Offset(.32, .62);
      expect((inverse.map(map.map(bubble)) - bubble).distance, lessThan(1e-10));
      expect(
        QuadProjection.between(List.filled(4, Offset.zero), target),
        isNull,
      );
    },
  );

  test(
    'preview projection preserves aspect ratio and applies centered crop',
    () {
      const source = Size(900, 1200);
      const view = Size(360, 640);
      expect(
        previewPoint(const Offset(.5, .5), source, view),
        const Offset(180, 320),
      );
      expect(previewPoint(Offset.zero, source, view), const Offset(-60, 0));
      expect(
        previewPoint(const Offset(1, 1), source, view),
        const Offset(420, 640),
      );
      expect(
        previewPoint(const Offset(.5, .5), const Size(1080, 1920), view),
        const Offset(180, 320),
      );
    },
  );
}

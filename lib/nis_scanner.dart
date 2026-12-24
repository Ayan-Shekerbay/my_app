import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'engine.dart';
import 'models.dart';
import 'nis_client.dart';
import 'scan_batch.dart';

class NisScanner extends StatefulWidget {
  const NisScanner({
    super.key,
    required this.client,
    required this.authenticate,
  });

  final NisClient client;
  final Future<bool> Function() authenticate;

  @override
  State<NisScanner> createState() => _NisScannerState();
}

enum _ScanStage { capturing, reading, sending, processing }

class _PendingScan {
  _PendingScan(this.receipt, this.logicalScan, this.photo);

  final String receipt, logicalScan;
  XFile? photo;
}

class _NisScannerState extends State<NisScanner> with WidgetsBindingObserver {
  CameraController? _camera;
  Future<void>? _closing;
  bool _opening = false;
  bool _foreground = true;
  bool _checkingFrame = false;
  bool _busy = false;
  bool _cameraFailed = false;
  bool _canRetake = false;
  bool _skipRescan = false;
  bool _torch = false;
  bool _changingTorch = false;
  bool _summaryOpen = false;
  bool _summaryRetry = false;
  bool _refreshing = false;
  bool _sharedStale = false;
  Timer? _progressTimer;
  int _batchGeneration = 0;
  bool _guideReady = false;
  int _lastFrame = 0;
  XFile? _photo;
  String? _receipt, _retryOf, _logicalScan;
  ScanStatus? _outcome;
  ScanProgress? _progress;
  String? _problem;
  _ScanStage _stage = _ScanStage.capturing;
  String _hint = qualityMessages[3];
  final _stable = StableFrames();
  final _turn = PageTurn();
  final _totals = ScanBatchTotals();
  final _pending = <_PendingScan>[];
  bool _uploading = false;
  String? _uploadProblem;
  static const _pendingLimit = 8;
  late final _layouts = <String, Future<OmrEngine>>{
    'D1': _guide,
    'KZ': _loadGuide('nis-kz'),
    'RU': _loadGuide('nis-ru'),
  };
  final _visibleTime = Stopwatch()..start();
  late final Future<OmrEngine> _guide = _loadGuide();

  Future<OmrEngine> _loadGuide([String name = 'nis-day1']) async {
    // Preview checks the page geometry and image quality before capture.
    // The server selects the answer layout and reads the high-resolution JPG.
    final template = SheetTemplate.decode(
      await rootBundle.loadString('assets/templates/$name.json'),
    );
    return OmrEngine(template, template.rows.length, OmrMode.native);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_openCamera());
    _progressTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_refreshShared()),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (_foreground == foreground) return;
    _foreground = foreground;
    if (foreground) {
      _visibleTime.start();
      unawaited(_openCamera());
      unawaited(_refreshShared());
    } else {
      _visibleTime.stop();
      _turn.breakSequence();
      _stable.reset();
      final camera = _camera;
      if (camera != null) {
        setState(() => _camera = null);
        _closing = camera.dispose();
      }
    }
  }

  Future<void> _openCamera() async {
    if (_opening ||
        _camera != null ||
        !_foreground ||
        _summaryOpen ||
        !mounted) {
      return;
    }
    _opening = true;
    CameraController? pending;
    try {
      await _closing;
      final devices = await availableCameras();
      final rear = devices.where(
        (device) => device.lensDirection == CameraLensDirection.back,
      );
      if (rear.isEmpty) throw CameraException('missing', 'Артқы камера жоқ');
      final camera = CameraController(
        rear.first,
        ResolutionPreset.ultraHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      pending = camera;
      await camera.initialize();
      await camera.lockCaptureOrientation(DeviceOrientation.portraitUp);
      if (!_foreground || !mounted) return;
      await _startFrames(camera);
      if (!_foreground || !mounted) return;
      setState(() {
        _camera = camera;
        _cameraFailed = false;
        _torch = false;
      });
      pending = null;
    } on CameraException catch (error) {
      if (!mounted || !_foreground) return;
      setState(() {
        _cameraFailed = true;
        _hint = error.code.startsWith('CameraAccessDenied')
            ? 'Телефон баптауларынан камераға рұқсат беріңіз.'
            : 'Камера ашылмады.';
      });
    } finally {
      await pending?.dispose();
      _opening = false;
    }
  }

  Future<void> _startFrames(CameraController camera) =>
      camera.startImageStream((image) => unawaited(_frame(camera, image)));

  bool _activeCamera(CameraController camera) =>
      mounted && _foreground && !_summaryOpen && _camera == camera;

  Future<void> _resumeFrames(CameraController camera) async {
    if (!_activeCamera(camera) || camera.value.isStreamingImages) return;
    try {
      await _startFrames(camera);
    } on CameraException {
      if (!_activeCamera(camera)) return;
      setState(() {
        _camera = null;
        _cameraFailed = true;
        _hint = 'Камераның алдын ала көрінісі ашылмады.';
      });
      _closing = camera.dispose();
    }
  }

  Future<void> _frame(CameraController camera, CameraImage image) async {
    if (!_activeCamera(camera) || _checkingFrame) return;
    final receipt = _receipt;
    if (receipt != null && _turn.removed) {
      _advance();
      return;
    }
    if (receipt == null &&
        (_busy ||
            _problem != null ||
            _uploadProblem != null ||
            _pending.length >= _pendingLimit)) {
      return;
    }
    final now = _visibleTime.elapsedMilliseconds;
    if (now - _lastFrame < 140) return;
    _checkingFrame = true;
    _lastFrame = now;
    try {
      final guide = await (await _guide).read(
        image,
        camera.description.sensorOrientation,
      );
      if (!_activeCamera(camera) || _receipt != receipt) return;
      if (receipt != null) {
        // The marker detector checks only bright enough frames. A dark desk
        // after removing the sheet also has no visible registration marks.
        final removed = _turn.observe(
          pageMissing: guide.quality == 3 || guide.quality == 1,
        );
        if (removed && _outcome != null) setState(() {});
        _advance();
        return;
      }
      if (_busy ||
          _problem != null ||
          _changingTorch ||
          _uploadProblem != null ||
          _pending.length >= _pendingLimit) {
        return;
      }
      if (_stable.add(guide)) {
        unawaited(_capture());
        return;
      }
      final hint = guide.quality == 0
          ? 'Кадр анық. Автоматты түсіру үшін телефонды қозғалтпаңыз.'
          : qualityMessages[guide.quality];
      if (_hint != hint || _guideReady != (guide.quality == 0)) {
        setState(() {
          _hint = hint;
          _guideReady = guide.quality == 0;
        });
      }
    } on PlatformException {
      _stable.reset();
      _turn.breakSequence();
      if (_activeCamera(camera) && _receipt == null) {
        const hint =
            'Кадр сапасын тексеру мүмкін болмады. Камераны қайта ашыңыз.';
        if (_hint != hint) {
          setState(() {
            _problem = hint;
            _canRetake = true;
          });
        }
      }
    } finally {
      _checkingFrame = false;
    }
  }

  Future<void> _capture() async {
    final camera = _camera;
    if (camera == null || _busy || _receipt != null || !_foreground) return;
    setState(() {
      _busy = true;
      _problem = null;
      _canRetake = false;
      _stage = _ScanStage.capturing;
    });
    try {
      if (camera.value.isStreamingImages) await camera.stopImageStream();
      if (!mounted || !_foreground || _camera != camera) return;
      final photo = await camera.takePicture();
      if (!mounted) {
        await _delete(photo);
        return;
      }
      _photo = photo;
      _receipt = NisClient.captureId();
      _logicalScan ??= _receipt;
      _turn.reset();
      unawaited(_resumeFrames(camera));
      if (_retryOf == null &&
          await _queueEstimate(photo, camera.description.sensorOrientation)) {
        return;
      }
      if (mounted) await _send();
    } on CameraException {
      if (mounted) {
        setState(() => _problem = 'Фото түсірілмеді. Қайта сканерлеңіз.');
      }
    } finally {
      if (mounted) _finishSend();
    }
  }

  Future<bool> _queueEstimate(XFile photo, int rotation) async {
    _showStage(_ScanStage.reading);
    final id = _receipt!;
    const order = ['D1', 'KZ', 'RU'];
    final candidates = [...order];
    final tried = <String>{};
    String? knownToken;
    try {
      final bytes = await photo.length();
      if (bytes <= 0 || bytes > 25 * 1024 * 1024) return false;
      while (mounted && candidates.isNotEmpty) {
        final layout = candidates.removeAt(0);
        if (!tried.add(layout)) continue;
        final reading = await (await _layouts[layout]!).readPhoto(
          photo.path,
          rotation,
          false,
        );
        final token = legacySheetToken(reading.qr) ?? knownToken;
        if (!mounted ||
            token == null ||
            reading.quality != 0 ||
            reading.answers.isEmpty ||
            reading.answers.any((mark) => mark < blank || mark > 3)) {
          continue;
        }
        final marks = reading.answers.map((mark) => '-ABCD'[mark + 1]).join();
        final data = await widget.client
            .estimate(id, token: token, layout: layout, answers: marks)
            .timeout(const Duration(seconds: 5));
        if (!mounted) return false;
        if (data['state'] == 'layout_needed') {
          final expected = data['layout'];
          if (expected is! String ||
              !_layouts.containsKey(expected) ||
              tried.contains(expected)) {
            return false;
          }
          knownToken = token;
          candidates
            ..clear()
            ..add(expected);
          continue;
        }
        if (data['state'] != 'estimate') return false;
        setState(() {
          _outcome = ScanStatus.fromJson(data);
          _pending.add(_PendingScan(id, _logicalScan!, photo));
          _photo = null;
        });
        unawaited(_uploadPending());
        return true;
      }
    } on NisError {
      return false;
    } on TimeoutException {
      return false;
    } on PlatformException {
      return false;
    } on IOException {
      return false;
    }
    return false;
  }

  Future<void> _retryPending() async {
    if (_uploading || _busy) return;
    if (_pendingAuth) {
      setState(() => _busy = true);
      final signedIn = await widget.authenticate();
      if (!mounted) return;
      setState(() => _busy = false);
      if (!signedIn) return;
    }
    if (mounted) await _uploadPending();
  }

  bool _pendingAuth = false;

  Future<void> _uploadPending() async {
    if (_uploading || _pending.isEmpty) return;
    setState(() {
      _uploading = true;
      _uploadProblem = null;
      _pendingAuth = false;
    });
    try {
      while (mounted && _pending.isNotEmpty) {
        final current = _pending.first;
        final photo = current.photo;
        final ScanStatus initial;
        if (photo != null) {
          initial = await widget.client.submit(current.receipt, photo);
          current.photo = null;
          await _delete(photo);
        } else {
          initial = await widget.client.status(current.receipt);
        }
        var result = initial;
        final wait = Stopwatch()..start();
        while (mounted &&
            result.processing &&
            wait.elapsed < const Duration(seconds: 60)) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (!mounted) return;
          result = await widget.client.status(current.receipt);
        }
        if (!mounted) return;
        if (result.processing) {
          setState(
            () => _uploadProblem = 'Сервер кезегінде. Күйін қайта тексеріңіз.',
          );
          return;
        }
        setState(() {
          _pending.removeAt(0);
          _storeResult(result, current.receipt, current.logicalScan);
        });
      }
    } on NisError catch (error) {
      if (!mounted) return;
      setState(() {
        _uploadProblem = error.message;
        _pendingAuth = error.expired;
      });
    } on IOException {
      if (mounted) {
        setState(() => _uploadProblem = 'Кезектегі фотоны ашу мүмкін болмады.');
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  void _storeResult(
    ScanStatus result,
    String receipt,
    String logicalScan, {
    String? retryOf,
  }) {
    if (_receipt == receipt) _outcome = result;
    if (result.progress != null) {
      _progress = result.progress;
      _sharedStale = false;
    }
    _totals.add(
      result,
      capture: logicalScan,
      receipt: receipt,
      retryOf: retryOf,
    );
  }

  Future<void> _send({bool recover = false}) async {
    final receipt = _receipt!;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        var outcome = await _uploadOrCheck(
          receipt,
          recover: recover || attempt > 0,
        );
        final wait = Stopwatch()..start();
        while (outcome.processing &&
            wait.elapsed < const Duration(seconds: 45)) {
          if (!mounted) return;
          _showStage(_ScanStage.processing);
          await Future<void>.delayed(const Duration(seconds: 1));
          if (!mounted) return;
          outcome = await widget.client.status(receipt);
        }
        if (!mounted) return;
        setState(() {
          if (outcome.processing) {
            _problem = 'Сервер сканды әлі өңдеп жатыр.';
          } else {
            _storeResult(outcome, receipt, _logicalScan!, retryOf: _retryOf);
          }
        });
        return;
      } on NisError catch (error) {
        if (!mounted) return;
        if (error.expired && attempt == 0 && await widget.authenticate()) {
          continue;
        }
        if (mounted) {
          setState(() {
            _problem = error.message;
            _canRetake =
                _photo != null &&
                const [400, 413, 415].contains(error.statusCode);
          });
        }
        return;
      } on IOException {
        if (mounted) {
          setState(() {
            _problem = 'Фотоны ашу мүмкін болмады.';
            _canRetake = true;
          });
        }
        return;
      }
    }
  }

  void _finishSend() {
    setState(() => _busy = false);
    final outcome = _outcome;
    if (_summaryRetry &&
        outcome?.registered == true &&
        outcome?.needsReview == false) {
      _openSummary();
    }
  }

  Future<void> _refreshShared() async {
    if (!mounted || !_foreground || _refreshing || _busy) return;
    final receipts = _totals.receipts;
    if (receipts.isEmpty) return;
    final current = _progress?.scope;
    if (!_summaryOpen) receipts.removeWhere((scope, _) => scope != current);
    if (receipts.isEmpty) return;

    _refreshing = true;
    final generation = _batchGeneration;
    var stale = false;
    try {
      for (final entry in receipts.entries) {
        ScanProgress? progress;
        try {
          progress = await widget.client.progress(entry.value);
        } on NisError {
          // Keep the last confirmed count while this connection is unavailable.
          stale = true;
        }
        if (!mounted || !_foreground || generation != _batchGeneration) return;
        if (progress == null) {
          stale = true;
          continue;
        }
        setState(() {
          if (_totals.updateProgress(entry.key, entry.value, progress!) &&
              _progress?.scope == entry.key) {
            _progress = progress;
          }
        });
      }
      if (_sharedStale != stale) setState(() => _sharedStale = stale);
    } finally {
      _refreshing = false;
    }
  }

  void _showStage(_ScanStage stage) {
    if (mounted && _stage != stage) setState(() => _stage = stage);
  }

  Future<ScanStatus> _uploadOrCheck(
    String receipt, {
    required bool recover,
  }) async {
    final photo = _photo;
    if (photo == null) {
      _showStage(_ScanStage.processing);
      return widget.client.status(receipt);
    }
    _showStage(_ScanStage.sending);
    ScanStatus? existing;
    if (recover) {
      // A response can be lost after the server saves the scan.
      try {
        existing = await widget.client.status(receipt);
      } on NisError catch (error) {
        if (error.statusCode != 404) rethrow;
      }
    }
    final outcome =
        existing ??
        await widget.client.submit(receipt, photo, retryOf: _retryOf);
    _photo = null;
    await _delete(photo);
    return outcome;
  }

  Future<void> _retry() async {
    if (_busy || _receipt == null) return;
    setState(() {
      _busy = true;
      _problem = null;
      _stage = _photo == null ? _ScanStage.processing : _ScanStage.sending;
    });
    try {
      await _send(recover: true);
    } finally {
      if (mounted) _finishSend();
    }
  }

  bool get _offerRescan {
    final outcome = _outcome;
    return !_skipRescan &&
        outcome != null &&
        (outcome.canRescan ||
            (_retryOf != null &&
                outcome.duplicate &&
                outcome.progress == null));
  }

  void _advance() {
    if (_offerRescan || _summaryRetry) return;
    if (_turn.ready(
      _visibleTime.elapsed,
      resultShown: _outcome != null && !_busy,
    )) {
      _clearCapture();
    }
  }

  void _clearCapture({bool keepRetry = false}) {
    final photo = _photo;
    setState(() {
      _photo = null;
      _receipt = null;
      _outcome = null;
      _problem = null;
      _canRetake = false;
      _skipRescan = false;
      _guideReady = false;
      if (!keepRetry) {
        _retryOf = null;
        _logicalScan = null;
      }
      _hint = qualityMessages[3];
    });
    _stable.reset();
    _turn.reset();
    if (photo != null) unawaited(_delete(photo));
  }

  Future<void> _retake() async {
    if (_busy) return;
    _clearCapture(keepRetry: _retryOf != null);
    final camera = _camera;
    if (camera != null) {
      setState(() => _camera = null);
      _closing = camera.dispose();
    }
    await _openCamera();
  }

  Future<void> _rescanPage() async {
    if (_busy || !_offerRescan) return;
    if (_outcome!.canRescan && !(_outcome!.duplicate && _retryOf != null)) {
      _retryOf = _receipt;
    }
    _clearCapture(keepRetry: true);
    if (_camera case final camera?) {
      await _resumeFrames(camera);
    } else {
      await _openCamera();
    }
  }

  Future<void> _toggleTorch() async {
    final camera = _camera;
    if (camera == null || _busy || _changingTorch) return;
    final enabled = !_torch;
    setState(() => _changingTorch = true);
    _stable.reset();
    try {
      await camera.setFlashMode(enabled ? FlashMode.torch : FlashMode.off);
      if (_activeCamera(camera)) setState(() => _torch = enabled);
    } on CameraException {
      if (mounted && _activeCamera(camera)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Камера шамын өзгерту мүмкін болмады.')),
        );
      }
    } finally {
      if (mounted) setState(() => _changingTorch = false);
    }
  }

  void _openSummary() {
    if (_busy ||
        _summaryOpen ||
        _changingTorch ||
        _pending.isNotEmpty ||
        (_receipt != null && _outcome == null)) {
      return;
    }
    final camera = _camera;
    setState(() {
      _summaryOpen = true;
      _camera = null;
    });
    _stable.reset();
    if (camera != null) _closing = camera.dispose();
    unawaited(_refreshShared());
  }

  Future<void> _leaveSummary({bool reset = false, ScanIssue? issue}) async {
    setState(() {
      _summaryOpen = false;
      _summaryRetry = issue != null;
      if (reset) {
        _totals.clear();
        _progress = null;
        _sharedStale = false;
        _batchGeneration++;
      }
      if (issue != null) {
        _logicalScan = issue.capture;
        _retryOf = issue.retryOf;
      }
    });
    if (reset || issue != null) {
      _clearCapture(keepRetry: issue != null);
    }
    await _openCamera();
  }

  static Future<void> _delete(XFile photo) async {
    try {
      await File(photo.path).delete();
    } on FileSystemException {
      // Android manages files in the camera plugin's temporary cache.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _progressTimer?.cancel();
    final camera = _camera;
    if (camera != null) unawaited(camera.dispose());
    final photo = _photo;
    if (photo != null) unawaited(_delete(photo));
    for (final item in _pending) {
      if (item.photo case final image?) unawaited(_delete(image));
    }
    super.dispose();
  }

  String _number(String value) => value.endsWith('.00')
      ? value.substring(0, value.length - 3)
      : value.replaceFirst('.', ',');

  (String, IconData) get _status {
    if (_busy) {
      return switch (_stage) {
        _ScanStage.capturing => ('Фото түсірілуде', Icons.camera_alt_outlined),
        _ScanStage.reading => (
          'Телефон парақты оқып жатыр',
          Icons.document_scanner_outlined,
        ),
        _ScanStage.sending => ('Жіберілуде', Icons.cloud_upload_outlined),
        _ScanStage.processing => ('Сервер тексеріп жатыр', Icons.hourglass_top),
      };
    }
    if (_problem != null) {
      if (_receipt == null) return ('Камера', Icons.camera_alt_outlined);
      if (_photo != null) {
        return ('Жіберу расталмады', Icons.cloud_off_outlined);
      }
      return ('Нәтиже күтілуде', Icons.info_outline);
    }
    if (_outcome?.duplicate == true) {
      return ('Бұл парақ бұрын қабылданған', Icons.copy_outlined);
    }
    return switch (_outcome?.state) {
      'saved' || 'scored' => ('Сақталды', Icons.check_circle_outline),
      'estimate' => (
        'Серверлік тексеріс күтілуде',
        Icons.cloud_upload_outlined,
      ),
      'unmatched' => ('Тексеру қажет', Icons.info_outline),
      _ => ('Парақты кадрға алыңыз', Icons.document_scanner_outlined),
    };
  }

  @override
  Widget build(BuildContext context) {
    if (_summaryOpen) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(_leaveSummary());
        },
        child: ScanBatchSummary(
          saved: _totals.saved,
          review: _totals.review,
          classes: _totals.classes,
          issues: _totals.issues,
          stale: _sharedStale,
          onRetry: (issue) => _leaveSummary(issue: issue),
          onReset: () => _leaveSummary(reset: true),
          onContinue: _leaveSummary,
        ),
      );
    }
    final camera = _camera;
    final photo = _photo;
    final outcome = _outcome;
    final progress = _progress;
    final (status, statusIcon) = _status;
    final score = outcome?.score;
    final maximum = outcome?.maximum;
    final problem = _problem;
    return PopScope(
      canPop: _pending.isEmpty,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Сканерлеу'),
          actions: [
            IconButton(
              onPressed: camera == null || _busy || _changingTorch
                  ? null
                  : _toggleTorch,
              tooltip: _torch ? 'Шамды өшіру' : 'Шамды қосу',
              icon: Icon(_torch ? Icons.flashlight_on : Icons.flashlight_off),
            ),
            if (_totals.saved > 0 || _totals.review > 0 || progress != null)
              TextButton(
                onPressed:
                    _busy ||
                        _changingTorch ||
                        _pending.isNotEmpty ||
                        (_receipt != null && outcome == null)
                    ? null
                    : _openSummary,
                child: Text(_summaryRetry ? 'Қорытынды' : 'Топтаманы аяқтау'),
              ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                child: Wrap(
                  spacing: 16,
                  runSpacing: 4,
                  children: [
                    Text('${_totals.saved} парақ сақталды'),
                    Text('${_totals.review} парақ тексеруді қажет етеді'),
                    if (_pending.isNotEmpty)
                      Text('Сервер кезегінде · ${_pending.length}'),
                  ],
                ),
              ),
              if (_uploadProblem case final problem?)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: ListTile(
                    title: Text(problem),
                    trailing: TextButton(
                      onPressed: _busy || _uploading ? null : _retryPending,
                      child: const Text('Кезекті жалғастыру'),
                    ),
                  ),
                ),
              if (progress != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: ScanProgressCard(
                    progress: progress,
                    previous: outcome?.progress == null,
                    stale: _sharedStale,
                  ),
                ),
              Expanded(
                child: ColoredBox(
                  color: Colors.black,
                  child: Center(
                    child: photo != null
                        ? Image.file(
                            File(photo.path),
                            cacheWidth: 900,
                            fit: BoxFit.contain,
                            errorBuilder: (_, _, _) => const SizedBox.shrink(),
                          )
                        : camera != null && camera.value.isInitialized
                        ? CameraPreview(
                            camera,
                            child: CustomPaint(
                              painter: PageGuidePainter(ready: _guideReady),
                            ),
                          )
                        : _cameraFailed
                        ? FilledButton(
                            onPressed: _openCamera,
                            child: const Text('Камераны ашу'),
                          )
                        : const CircularProgressIndicator(),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Semantics(
                      liveRegion: true,
                      child: Row(
                        children: [
                          Icon(
                            statusIcon,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              status,
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    if (outcome != null &&
                        score != null &&
                        maximum != null) ...[
                      Text(
                        'Дұрыс жауап: ${outcome.correct}${outcome.questions == null ? '' : '/${outcome.questions}'}',
                      ),
                      Text(
                        '${outcome.preliminary ? 'Алдын ала балл' : 'Балл'}: ${_number(score)}/${_number(maximum)}',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      if (outcome.review.isNotEmpty) Text(outcome.review),
                    ],
                    if (outcome != null &&
                        (!outcome.duplicate || _offerRescan) &&
                        outcome.message.isNotEmpty)
                      Semantics(liveRegion: true, child: Text(outcome.message)),
                    if (outcome != null && !_offerRescan && !_summaryRetry)
                      Text(
                        _turn.removed
                            ? 'Келесі параққа дайындалып жатыр…'
                            : 'Парақты кадрдан алыңыз.',
                      ),
                    if (outcome == null && (!_busy || problem != null))
                      Semantics(
                        liveRegion: true,
                        child: Text(problem ?? _hint),
                      ),
                    const SizedBox(height: 10),
                    if (_busy)
                      const LinearProgressIndicator()
                    else if (problem != null)
                      FilledButton(
                        onPressed: _receipt == null || _canRetake
                            ? _retake
                            : _retry,
                        child: Text(
                          _receipt == null || _canRetake
                              ? 'Қайта сканерлеу'
                              : photo == null
                              ? 'Күйін тексеру'
                              : 'Осы фотоны қайта жіберу',
                        ),
                      )
                    else if (_offerRescan)
                      Wrap(
                        spacing: 8,
                        children: [
                          FilledButton(
                            onPressed: _changingTorch ? null : _rescanPage,
                            child: const Text('Осы парақты қайта сканерлеу'),
                          ),
                          if (!_summaryRetry)
                            TextButton(
                              onPressed: () =>
                                  setState(() => _skipRescan = true),
                              child: const Text('Келесі параққа өту'),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String? _serverTimestamp(String? value) {
  if (value == null || DateTime.tryParse(value) == null || value.length < 19) {
    return null;
  }
  // Keep the date and clock in the server's timezone on every device.
  final date = value.substring(0, 10).split('-').reversed.join('.');
  return '$date ${value.substring(11, 19)}';
}

class ScanProgressCard extends StatelessWidget {
  const ScanProgressCard({
    super.key,
    required this.progress,
    this.previous = false,
    this.summary = false,
    this.stale = false,
  });

  final ScanProgress progress;
  final bool previous, summary, stale;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: theme.colorScheme.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (previous)
              Text('Соңғы танылған сынып', style: theme.textTheme.labelSmall),
            Text(
              progress.exam,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            for (final section in progress.sections)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Semantics(
                  selected: section.number == progress.currentSection,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${progress.group} · ${section.number}-бөлім · '
                        '${section.accepted}/${section.expected} қабылданды · '
                        '${section.absent == null ? '' : '${section.absent} оқушы қатыспады · '}'
                        '${section.missing} парақ жетіспейді'
                        '${summary ? ' · ${section.review} тексеру қажет' : ''}',
                        style: section.number == progress.currentSection
                            ? theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                                color: theme.colorScheme.onSurface,
                              )
                            : theme.textTheme.bodyMedium,
                      ),
                      if (summary)
                        Text(
                          'Соңғы өзгеріс · ${_serverTimestamp(section.updatedAt) ?? '—'}',
                          style: theme.textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
              ),
            if (stale)
              Text(
                'Санақ алынған уақыт · ${_serverTimestamp(progress.fetchedAt) ?? '—'}',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ),
      ),
    );
  }
}

class ScanBatchSummary extends StatelessWidget {
  const ScanBatchSummary({
    super.key,
    required this.saved,
    required this.review,
    required this.classes,
    this.issues = const [],
    this.stale = false,
    this.onRetry,
    this.onReset,
    this.onContinue,
  });

  final int saved, review;
  final List<ScanProgress> classes;
  final List<ScanIssue> issues;
  final bool stale;
  final ValueChanged<ScanIssue>? onRetry;
  final VoidCallback? onReset, onContinue;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Топтама қорытындысы'),
      leading: BackButton(onPressed: onContinue),
    ),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('Осы топтамада', style: Theme.of(context).textTheme.titleMedium),
          Text('$saved парақ сақталды · $review парақ тексеруді қажет етеді'),
          if (classes.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Text('Тест пен сынып анықталмады.'),
            ),
          for (final progress in classes)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: ScanProgressCard(
                progress: progress,
                summary: true,
                stale: stale,
              ),
            ),
          if (stale)
            const Text('Ортақ санақ жаңармады. Соңғы дерек көрсетілген.'),
          if (issues.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text(
              'Тексеруді қажет ететін скандар',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            for (final issue in issues)
              Card(
                key: ValueKey(issue.capture),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (issue.progress case final progress?)
                        Text(
                          '${progress.exam} · ${progress.group} · ${progress.currentSection}-бөлім',
                        ),
                      Text(issue.reason),
                      if (issue.retryOf != null && onRetry != null)
                        TextButton(
                          onPressed: () => onRetry!(issue),
                          child: const Text('Осы парақты қайта сканерлеу'),
                        ),
                    ],
                  ),
                ),
              ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            onPressed: onReset ?? () => Navigator.pop(context, true),
            child: const Text('Жаңа топтама'),
          ),
          TextButton(
            onPressed: onContinue ?? () => Navigator.pop(context, false),
            child: const Text('Сканерлеуді жалғастыру'),
          ),
        ],
      ),
    ),
  );
}

class PageGuidePainter extends CustomPainter {
  const PageGuidePainter({required this.ready});

  final bool ready;

  @override
  void paint(Canvas canvas, Size size) {
    const aspect = 595 / 842;
    final width = math.min(size.width * .91, size.height * .91 * aspect);
    final frame = Rect.fromCenter(
      center: size.center(Offset.zero),
      width: width,
      height: width / aspect,
    );
    final length = math.min(26.0, width * .11);
    final corners = Path();
    for (final (point, horizontal, vertical) in [
      (frame.topLeft, 1.0, 1.0),
      (frame.topRight, -1.0, 1.0),
      (frame.bottomLeft, 1.0, -1.0),
      (frame.bottomRight, -1.0, -1.0),
    ]) {
      corners
        ..moveTo(point.dx, point.dy + vertical * length)
        ..lineTo(point.dx, point.dy)
        ..lineTo(point.dx + horizontal * length, point.dy);
    }
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 6
      ..color = Colors.black87;
    canvas.drawPath(corners, paint);
    paint
      ..strokeWidth = 3
      ..color = ready ? const Color(0xff60e6ae) : Colors.white;
    canvas.drawPath(corners, paint);
  }

  @override
  bool shouldRepaint(PageGuidePainter oldDelegate) =>
      oldDelegate.ready != ready;
}

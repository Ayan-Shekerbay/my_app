import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'engine.dart';
import 'models.dart';
import 'scan_debug.dart';
import 'store.dart';

class Scanner extends StatefulWidget {
  const Scanner({
    super.key,
    required this.store,
    required this.template,
    required this.exam,
    this.mode = OmrMode.native,
    this.keyCapture = false,
  });
  final LocalStore store;
  final SheetTemplate template;
  final Exam exam;
  final OmrMode mode;
  final bool keyCapture;

  @override
  State<Scanner> createState() => _ScannerState();
}

class _ScannerState extends State<Scanner> with WidgetsBindingObserver {
  CameraController? _camera;
  int _generation = 0;
  bool _busy = false, _saving = false, _torch = false, _hold = false;
  bool _batch = true, _stable = false;
  int _missing = 0;
  int _lastFrame = 0, _lastCapture = 0;
  bool _debug = false;
  FrameReading? _captured, _captureGuide, _diagnostic;
  Uint8List? _original;
  String _message = 'Камера ашылып жатыр';
  String? _lockedToken, _blockedToken;
  FrameReading? _reading;
  Student? _student;
  double _zoom = 1, _maximumZoom = 1, _minimumZoom = 1;
  bool _cameraError = false;
  final _stableFrames = StableFrames();
  late final _engine = OmrEngine(
    widget.template,
    widget.exam.count,
    widget.mode,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_open());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_camera == null) unawaited(_open());
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _generation++;
      final camera = _camera;
      setState(() {
        _camera = null;
        _reading = null;
        _captured = _captureGuide = null;
        _stable = false;
      });
      _stableFrames.reset();
      if (camera != null) unawaited(camera.dispose());
    }
  }

  Future<void> _open() async {
    final generation = ++_generation;
    CameraController? pending;
    try {
      final devices = await availableCameras();
      final rear = devices.where(
        (camera) => camera.lensDirection == CameraLensDirection.back,
      );
      if (rear.isEmpty) throw CameraException('missing', 'Артқы камера жоқ');
      if (!mounted || generation != _generation) return;
      final camera = CameraController(
        rear.first,
        ResolutionPreset.ultraHigh,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      pending = camera;
      await camera.initialize();
      await camera.lockCaptureOrientation(DeviceOrientation.portraitUp);
      final min = await camera.getMinZoomLevel();
      final max = await camera.getMaxZoomLevel();
      if (!mounted || generation != _generation) {
        await camera.dispose();
        return;
      }
      await _startStream(camera, generation);
      if (!mounted || generation != _generation) {
        await camera.dispose();
        return;
      }
      setState(() {
        _camera = camera;
        _minimumZoom = _zoom = min;
        _maximumZoom = max;
        _torch = false;
        _cameraError = false;
        _message = qualityMessages[3];
      });
    } catch (error) {
      await pending?.dispose();
      if (!mounted || generation != _generation) return;
      setState(() {
        _cameraError = true;
        _message =
            error is CameraException &&
                error.code.startsWith('CameraAccessDenied')
            ? 'Камераға рұқсат беріңіз'
            : 'Камера ашылмады: $error';
      });
    }
  }

  Future<void> _startStream(CameraController camera, int generation) async {
    await camera.startImageStream((image) {
      if (mounted && generation == _generation) {
        unawaited(_frame(camera, image, generation));
      }
    });
  }

  bool _near(FrameReading a, FrameReading b) =>
      a.markers.length == 4 &&
      b.markers.length == 4 &&
      List.generate(
        4,
        (i) => (a.markers[i] - b.markers[i]).distance,
      ).every((distance) => distance <= .025);

  Future<void> _frame(
    CameraController camera,
    CameraImage image,
    int generation,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_busy || _saving || now - _lastFrame < 115) return;
    _busy = true;
    _lastFrame = now;
    try {
      final guide = await _engine.read(
        image,
        camera.description.sensorOrientation,
      );
      if (!mounted || generation != _generation) return;
      if (guide.quality != 0) {
        _stableFrames.reset();
        if (++_missing >= 3) {
          _lockedToken = null;
          _captureGuide = null;
          _captured = null;
        }
        setState(() {
          _reading = null;
          _stable = false;
          if (!_hold) _message = qualityMessages[guide.quality];
        });
        return;
      }
      _missing = 0;
      final stable = _stableFrames.add(guide);
      final previous = _captureGuide;
      final captured = _captured;
      final follows =
          previous != null && captured != null && _near(previous, guide);
      if (!follows) {
        _captureGuide = null;
        _captured = null;
      }
      setState(() {
        _reading = follows ? captured.onPreview(guide) : guide;
        _stable = follows;
        if (!_hold && !follows) _message = 'Камераны қозғалтпаңыз';
      });
      final acceptedAlready =
          captured != null &&
          follows &&
          (_lockedToken == null ||
              legacySheetToken(captured.qr) != _lockedToken);
      if (!stable || _hold || acceptedAlready || now - _lastCapture < 1700) {
        return;
      }
      _lastCapture = now;
      _stableFrames.reset();
      setState(() => _message = 'Анық фото түсірілуде');
      final picture = await _takePicture(camera, generation);
      try {
        final debug = _debug;
        final reading = await _engine.readPhoto(
          picture.path,
          camera.description.sensorOrientation,
          debug,
        );
        if (!mounted || generation != _generation) return;
        if (debug) {
          final bytes = await picture.readAsBytes();
          if (!mounted || generation != _generation) return;
          setState(() {
            _diagnostic = reading;
            _original = bytes;
          });
        }
        if (reading.quality != 0) {
          setState(() => _message = qualityMessages[reading.quality]);
          return;
        }
        final token = legacySheetToken(reading.qr);
        final qrValid =
            token != null ||
            (widget.keyCapture &&
                (reading.qr?.startsWith('BOMRKEY1:') ?? false));
        if (widget.template.mustReadQr && !qrValid) {
          setState(
            () => _message = 'QR код анықталмады. Парақты жақындатып көріңіз.',
          );
          return;
        }
        final projected = reading.onPreview(guide);
        if (projected == null) return;
        _captureGuide = guide;
        _captured = reading;
        await _accept(projected, token, generation);
      } finally {
        try {
          await File(picture.path).delete();
        } on FileSystemException {
          // The camera plugin manages its temporary cache.
        }
      }
    } catch (error) {
      if (mounted && generation == _generation) {
        setState(() => _message = 'Тану қатесі: $error');
      }
    } finally {
      _busy = false;
    }
  }

  Future<XFile> _takePicture(CameraController camera, int generation) async {
    var paused = false;
    try {
      try {
        return await camera.takePicture();
      } on CameraException {
        if (!mounted ||
            generation != _generation ||
            !camera.value.isStreamingImages) {
          rethrow;
        }
        await camera.stopImageStream();
        paused = true;
        return await camera.takePicture();
      }
    } finally {
      if (paused && mounted && generation == _generation) {
        await _startStream(camera, generation);
      }
    }
  }

  Future<void> _accept(
    FrameReading reading,
    String? token,
    int generation,
  ) async {
    var message = 'Тексеру сәтті аяқталды';
    if (token != _blockedToken && !_hold) _student = null;
    if (token != null && token == _lockedToken) {
      message = 'Осы парақ қабылданды. Келесі парақты көрсетіңіз.';
    }
    if (token != null &&
        token != _lockedToken &&
        !widget.keyCapture &&
        !_hold) {
      if (await widget.store.tokenBelongsToOtherExam(token, widget.exam.id!)) {
        if (mounted && generation == _generation) {
          setState(() {
            _reading = null;
            _captureGuide = null;
            _captured = null;
            _stable = false;
            _message = 'QR басқа тестке тіркелген';
          });
        }
        return;
      }
      _student = await widget.store.linkedStudent(token, widget.exam.id!);
      _blockedToken = token;
      if (_student == null) message = 'QR оқылды. Оқушыны таңдаңыз.';
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _reading = reading;
      _stable = true;
      if (!_hold) _message = message;
    });
    if (!widget.keyCapture &&
        _batch &&
        token != null &&
        token != _lockedToken &&
        _student != null &&
        !_hold) {
      await _save(reading, _student!, automatic: true);
    }
  }

  Future<void> _save(
    FrameReading reading,
    Student student, {
    bool automatic = false,
    bool retake = false,
    bool replace = false,
  }) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final token = legacySheetToken(reading.qr);
      await widget.store.save(
        widget.exam,
        student,
        token,
        reading.answers,
        retake: retake,
        replace: replace,
      );
      if (!mounted) return;
      _lockedToken = token;
      _blockedToken = token;
      _student = student;
      _stableFrames.reset();
      setState(() {
        _hold = !_batch || token == null;
        _message = reading.answers.any((answer) => answer < blank)
            ? 'Сақталды. Күмәнді жауаптар тексеруді қажет етеді.'
            : 'Нәтиже сақталды';
      });
      unawaited(HapticFeedback.mediumImpact());
      unawaited(SystemSound.play(SystemSoundType.click));
    } on DuplicateResult {
      if (!mounted) return;
      setState(() {
        _hold = true;
        _message = 'Бұл оқушының нәтижесі бар';
      });
      _lockedToken = legacySheetToken(reading.qr);
      final decision = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Қайталанған нәтиже'),
          content: Text('${student.name} · ${widget.exam.title}'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Өткізу'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, 'replace'),
              child: const Text('Ауыстыру'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, 'retake'),
              child: const Text('Қайта тапсыру'),
            ),
          ],
        ),
      );
      if (mounted && decision != null) {
        _saving = false;
        await _save(
          reading,
          student,
          retake: decision == 'retake',
          replace: decision == 'replace',
        );
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _hold = automatic;
          _message = 'Сақталмады: $error';
        });
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _chooseStudent(FrameReading reading) async {
    setState(() => _hold = true);
    final students = (await widget.store.students())
        .where(
          (student) =>
              widget.exam.group.isEmpty || student.group == widget.exam.group,
        )
        .toList();
    if (!mounted) return;
    final selected = await showModalBottomSheet<Student>(
      context: context,
      showDragHandle: true,
      builder: (context) => students.isEmpty
          ? const Padding(
              padding: EdgeInsets.all(24),
              child: Text('Бұл сыныпта оқушы жоқ. Оқушылар бөлімінен қосыңыз.'),
            )
          : ListView(
              children: students
                  .map(
                    (student) => ListTile(
                      title: Text(student.name),
                      subtitle: Text(student.group),
                      onTap: () => Navigator.pop(context, student),
                    ),
                  )
                  .toList(),
            ),
    );
    if (!mounted) return;
    if (selected == null) {
      setState(() => _hold = false);
      return;
    }
    setState(() => _student = selected);
    await _save(reading, selected);
  }

  Future<void> _setTorch(CameraController camera) async {
    try {
      await camera.setFlashMode(_torch ? FlashMode.off : FlashMode.torch);
      if (mounted) setState(() => _torch = !_torch);
    } on CameraException {
      if (mounted) setState(() => _message = 'Бұл камерада шам іске қосылмады');
    }
  }

  Future<void> _focus(CameraController camera, Offset at) async {
    try {
      await camera.setFocusMode(FocusMode.auto);
      await camera.setFocusPoint(at);
      await camera.setExposurePoint(at);
    } on CameraException {
      // Autofocus stays active on devices without a manual focus region.
    }
  }

  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_camera?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final camera = _camera;
    final reading = _reading;
    final score = reading == null || reading.answers.isEmpty
        ? null
        : Score(widget.exam, reading.answers);
    final hasRead = reading != null && reading.answers.isNotEmpty && _stable;
    return Scaffold(
      backgroundColor: const Color(0xff0b1716),
      appBar: AppBar(
        title: Text(widget.keyCapture ? 'Кілтті сканерлеу' : 'Тікелей сканер'),
        actions: [
          IconButton(
            tooltip: 'Диагностика режимі',
            isSelected: _debug,
            onPressed: () => setState(() {
              _debug = !_debug;
              _diagnostic = null;
              _original = null;
              _captured = _captureGuide = null;
              _stableFrames.reset();
            }),
            icon: const Icon(Icons.bug_report_outlined),
            selectedIcon: const Icon(Icons.bug_report),
          ),
          if (_debug && _diagnostic != null && _original != null)
            IconButton(
              tooltip: 'Диагностиканы ашу',
              onPressed: () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (_) => ScanDebug(
                    reading: _diagnostic!,
                    original: _original!,
                    templateId: widget.template.id,
                  ),
                ),
              ),
              icon: const Icon(Icons.analytics_outlined),
            ),
          if (camera != null && _stable)
            IconButton(
              tooltip: 'Фотосуретті қайта түсіру',
              icon: const Icon(Icons.refresh),
              onPressed: () => setState(() {
                _reading = _captured = _captureGuide = null;
                _stable = _hold = false;
                _lastCapture = 0;
                _stableFrames.reset();
              }),
            ),
          if (camera != null)
            IconButton(
              tooltip: 'Шам',
              onPressed: () => _setTorch(camera),
              icon: Icon(_torch ? Icons.flashlight_on : Icons.flashlight_off),
            ),
          if (!widget.keyCapture)
            IconButton(
              tooltip: _batch
                  ? 'Топтамалық режим қосулы'
                  : 'Топтамалық режим өшірулі',
              isSelected: _batch,
              onPressed: () => setState(() => _batch = !_batch),
              icon: const Icon(Icons.layers_outlined),
              selectedIcon: const Icon(Icons.layers),
            ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: camera == null
                    ? (_cameraError
                          ? FilledButton(
                              onPressed: _open,
                              child: const Text('Қайта қосу'),
                            )
                          : const CircularProgressIndicator())
                    : AspectRatio(
                        aspectRatio: 1 / camera.value.aspectRatio,
                        child: LayoutBuilder(
                          builder: (context, box) => GestureDetector(
                            onTapUp: (e) => _focus(
                              camera,
                              Offset(
                                e.localPosition.dx / box.maxWidth,
                                e.localPosition.dy / box.maxHeight,
                              ),
                            ),
                            child: CameraPreview(
                              camera,
                              child: IgnorePointer(
                                child: CustomPaint(
                                  painter: _Marks(reading, widget.exam),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
              ),
            ),
            if (camera != null && _maximumZoom > _minimumZoom)
              Slider(
                value: _zoom,
                min: _minimumZoom,
                max: _maximumZoom,
                label: '${_zoom.toStringAsFixed(1)}×',
                onChanged: (value) {
                  setState(() {
                    _zoom = value;
                    _reading = _captured = _captureGuide = null;
                    _stable = false;
                    _stableFrames.reset();
                  });
                  unawaited(
                    camera.setZoomLevel(value).catchError((Object _) {}),
                  );
                },
              ),
            Material(
              color: Theme.of(context).colorScheme.surface,
              child: SizedBox(
                width: double.infinity,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.exam.title,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      if (_student != null)
                        Text('${_student!.name} · ${_student!.group}'),
                      Text(_message),
                      if (score != null)
                        Text(
                          [
                            if (score.earned != null)
                              '${score.review > 0 ? 'Алдын ала ' : ''}${score.earned!.toStringAsFixed(1)} / '
                                  '${score.maximum!.toStringAsFixed(1)} · ${score.percent?.toStringAsFixed(1) ?? '—'}%',
                            if (score.earned == null && !widget.keyCapture)
                              'Жауап кілті жоқ',
                            if (score.earned != null)
                              'Дұрыс ${score.correct}, қате ${score.wrong}',
                            'Бос ${score.empty}, күмәнді ${score.review}',
                          ].join(' · '),
                        ),
                      if (hasRead && widget.keyCapture)
                        FilledButton(
                          onPressed: reading.answers.any((a) => a < 0)
                              ? null
                              : () => Navigator.pop(context, reading.answers),
                          child: const Text('Кілтті алдын ала қарау'),
                        ),
                      if (_hold && !_saving && !widget.keyCapture)
                        TextButton(
                          onPressed: () => setState(() {
                            _hold = false;
                            _student = null;
                            _stable = false;
                            _reading = _captured = _captureGuide = null;
                            _stableFrames.reset();
                          }),
                          child: const Text('Келесі парақ'),
                        ),
                      if (!_hold &&
                          hasRead &&
                          !_saving &&
                          !widget.keyCapture &&
                          (legacySheetToken(reading.qr) == null ||
                              legacySheetToken(reading.qr) != _lockedToken))
                        FilledButton(
                          onPressed: () => _chooseStudent(reading),
                          child: const Text('Оқушыны таңдап сақтау'),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Marks extends CustomPainter {
  const _Marks(this.reading, this.exam);
  final FrameReading? reading;
  final Exam exam;

  @override
  void paint(Canvas canvas, Size size) {
    final frame = reading;
    if (frame == null) return;
    Offset scale(Offset p) => previewPoint(p, frame.frameSize, size);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8;
    final outline = Path()..addPolygon(frame.corners.map(scale).toList(), true);
    canvas.drawPath(outline, paint..color = const Color(0xa050dfc7));
    final radius = size.width * .007;
    for (final marker in frame.markers) {
      canvas.drawCircle(
        scale(marker),
        radius,
        paint..color = const Color(0xa050dfc7),
      );
    }
    for (var i = 0; i < frame.overlay.length; i++) {
      final code = frame.answers[i];
      if (code >= 0) {
        final color = !exam.hasKey
            ? Colors.lightBlueAccent
            : exam.key[i] == code
            ? Colors.greenAccent
            : Colors.redAccent;
        canvas.drawCircle(
          scale(frame.overlay[i][code]),
          radius,
          paint..color = color,
        );
      } else {
        final color = switch (code) {
          blank => Colors.grey,
          multiple => Colors.orangeAccent,
          _ => Colors.yellowAccent,
        };
        for (final cell in frame.overlay[i]) {
          canvas.drawCircle(scale(cell), radius, paint..color = color);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_Marks oldDelegate) =>
      oldDelegate.reading != reading || oldDelegate.exam != exam;
}

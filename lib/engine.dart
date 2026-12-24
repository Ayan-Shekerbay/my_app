import 'dart:math' as math;
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';

import 'models.dart';

const qualityMessages = [
  'Парақ анықталды',
  'Жарық жеткіліксіз. Парақты жарығы мол жерге қойыңыз.',
  'Кадр бұлыңғыр. Телефонды қозғалтпай, фокус түскенше күтіңіз.',
  'Парақты толық кадрға сыйғызыңыз. Төрт қара маркер де көрінсін.',
  'Парақ алыс. Телефонды сәл жақындатыңыз.',
  'Парақ қиылып тұр. Телефонды сәл алыстатыңыз.',
  'Параққа көлеңке түсіп тұр. Жарықты біркелкі түсіріңіз.',
  'Жарық шағылысып тұр. Телефонның бұрышын сәл өзгертіңіз.',
  'Бланк шаблоны табылмады',
];

class FrameReading {
  const FrameReading(
    this.quality,
    this.qr,
    this.flipped,
    this.corners,
    this.answers,
    this.overlay, {
    this.markers = const [],
    this.frameSize = const Size(1, 1),
    this.paperCenters = const [],
    this.strengths = const [],
    this.confidence = const [],
    this.registration = const [],
    this.corrected,
    this.roi,
    this.upright,
  });
  final int quality;
  final String? qr;
  final bool flipped;
  final List<Offset> corners;
  final List<int> answers;
  final List<List<Offset>> overlay;
  final List<Offset> markers;
  final Size frameSize;
  final List<List<Offset>> paperCenters;
  final List<List<double>> strengths;
  final List<double> confidence, registration;
  final Uint8List? corrected, roi, upright;

  FrameReading? onPreview(FrameReading guide) {
    if (markers.length != 4 || guide.markers.length != 4) return null;
    final targets = flipped ? guide.markers.reversed.toList() : guide.markers;
    final projection = QuadProjection.between(markers, targets);
    if (projection == null) return null;
    return FrameReading(
      quality,
      qr,
      flipped,
      guide.corners,
      answers,
      overlay.map((row) => row.map(projection.map).toList()).toList(),
      markers: guide.markers,
      frameSize: guide.frameSize,
      paperCenters: paperCenters,
      strengths: strengths,
      confidence: confidence,
      registration: registration,
      corrected: corrected,
      roi: roi,
      upright: upright,
    );
  }
}

// Both inputs are in display-upright camera space. Resolve perspective
// between the still and live stream using the same four physical fiducials.
class QuadProjection {
  const QuadProjection._(this._coefficients);
  final List<double> _coefficients;

  static QuadProjection? between(List<Offset> from, List<Offset> to) {
    if (from.length != 4 || to.length != 4) return null;
    final equations = <List<double>>[];
    for (var i = 0; i < 4; i++) {
      final Offset(:dx, :dy) = from[i];
      final u = to[i].dx;
      final v = to[i].dy;
      equations.add([dx, dy, 1, 0, 0, 0, -u * dx, -u * dy, u]);
      equations.add([0, 0, 0, dx, dy, 1, -v * dx, -v * dy, v]);
    }
    for (var col = 0; col < 8; col++) {
      var pivot = col;
      for (var row = col + 1; row < 8; row++) {
        if (equations[row][col].abs() > equations[pivot][col].abs()) {
          pivot = row;
        }
      }
      final basis = equations[pivot];
      final divisor = basis[col];
      if (divisor.abs() < 1e-8) return null;
      equations[pivot] = equations[col];
      equations[col] = basis;
      for (var j = col; j < 9; j++) {
        basis[j] /= divisor;
      }
      for (var row = 0; row < 8; row++) {
        if (row == col) continue;
        final factor = equations[row][col];
        for (var j = col; j < 9; j++) {
          equations[row][j] -= factor * basis[j];
        }
      }
    }
    return QuadProjection._(equations.map((row) => row.last).toList());
  }

  Offset map(Offset point) {
    final c = _coefficients;
    final x = point.dx, y = point.dy;
    final scale = c[6] * x + c[7] * y + 1;
    return Offset(
      (c[0] * x + c[1] * y + c[2]) / scale,
      (c[3] * x + c[4] * y + c[5]) / scale,
    );
  }
}

// Analysis coordinates are normalized to the rotated full frame. The preview
// is centered and may have a different crop, so use a uniform cover scale.
Offset previewPoint(Offset normalized, Size source, Size preview) {
  final scale = math.max(
    preview.width / source.width,
    preview.height / source.height,
  );
  final content = Size(source.width * scale, source.height * scale);
  return Offset(
    normalized.dx * content.width + (preview.width - content.width) / 2,
    normalized.dy * content.height + (preview.height - content.height) / 2,
  );
}

class OmrEngine {
  OmrEngine(this.template, this.count, this.mode)
    : _geometry = template.geometry(count);
  final SheetTemplate template;
  final int count;
  final OmrMode mode;
  final Float32List _geometry;
  static const _channel = MethodChannel('kz.bilimomr.mobile/omr');
  bool _flipped = false;
  Future<Uint8List?>? _reference;

  Map<String, Object> get _parameters => {
    'geometry': _geometry,
    'rows': count,
    'options': template.options,
    'mode': mode.index,
    'hasQr': template.qr != null,
  };

  Future<FrameReading> read(CameraImage camera, int sensorRotation) async {
    final plane = camera.planes.first;
    final rotation = camera.width > camera.height ? sensorRotation : 0;
    final step = (math.max(camera.width, camera.height) / 900).ceil();
    final width = camera.width ~/ step;
    final height = camera.height ~/ step;
    final pixels = step == 1 ? plane.bytes : Uint8List(width * height);
    if (step > 1) {
      for (var y = 0; y < height; y++) {
        final source = y * step * plane.bytesPerRow;
        final target = y * width;
        for (var x = 0; x < width; x++) {
          pixels[target + x] = plane.bytes[source + x * step];
        }
      }
    }
    final raw = await _channel.invokeMapMethod<String, Object?>('analyze', {
      ..._parameters,
      'luma': pixels,
      'width': width,
      'height': height,
      'stride': step == 1 ? plane.bytesPerRow : width,
      'rotation': rotation,
    });
    return _parse(raw!, false);
  }

  Future<Uint8List?> _loadReference() async {
    if (!['nis-kz', 'nis-ru', 'nis-day1'].contains(template.id)) return null;
    final data = await rootBundle.load(
      'assets/templates/${template.id}-reference.png',
    );
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  Future<FrameReading> readPhoto(
    String path,
    int sensorRotation,
    bool debug,
  ) async {
    final reference = await (_reference ??= _loadReference());
    final raw = await _channel
        .invokeMapMethod<String, Object?>('analyzePhoto', {
          ..._parameters,
          'path': path,
          'rotation': sensorRotation,
          'debug': debug,
          'tryFlipped': _flipped,
          'reference': reference,
        });
    if (raw!['qr'] != null) _flipped = raw['flipped'] as bool;
    return _parse(raw, true);
  }

  FrameReading _parse(Map<String, Object?> raw, bool still) {
    final data = raw['data'] as Float32List;
    final quality = data.first.toInt();
    final frameSize = Size(data[1], data[2]);
    var cursor = 3;
    Offset point() {
      final result = Offset(data[cursor], data[cursor + 1]);
      cursor += 2;
      return result;
    }

    final outline = List.generate(4, (_) => point());
    final markers = List.generate(4, (_) => point());
    final answers = <int>[];
    final overlay = <List<Offset>>[];
    final centers = <List<Offset>>[];
    final strength = <List<double>>[];
    final confidences = <double>[];
    final registration = <double>[];
    if (still && quality == 0) {
      for (var row = 0; row < count; row++) {
        answers.add(data[cursor++].toInt());
        confidences.add(data[cursor++]);
        registration.add(data[cursor++]);
        final photoPoints = <Offset>[];
        final pagePoints = <Offset>[];
        final fill = <double>[];
        for (var option = 0; option < template.options; option++) {
          fill.add(data[cursor++]);
          photoPoints.add(point());
          pagePoints.add(point());
        }
        overlay.add(photoPoints);
        centers.add(pagePoints);
        strength.add(fill);
      }
    }
    return FrameReading(
      quality,
      raw['qr'] as String?,
      raw['flipped'] as bool,
      outline,
      answers,
      overlay,
      markers: markers,
      frameSize: frameSize,
      paperCenters: centers,
      strengths: strength,
      confidence: confidences,
      registration: registration,
      corrected: raw['corrected'] as Uint8List?,
      roi: raw['roi'] as Uint8List?,
      upright: raw['upright'] as Uint8List?,
    );
  }
}

class StableFrames {
  StableFrames({this.requiredFrames = 3});
  final int requiredFrames;
  FrameReading? _previous;
  int _count = 0;

  void reset() {
    _previous = null;
    _count = 0;
  }

  bool add(FrameReading current) {
    if (current.quality != 0) {
      reset();
      return false;
    }
    final previous = _previous;
    final before = previous?.markers.isNotEmpty == true
        ? previous!.markers
        : previous?.corners;
    final after = current.markers.isNotEmpty
        ? current.markers
        : current.corners;
    final steady =
        previous != null &&
        previous.qr == current.qr &&
        previous.answers.join(',') == current.answers.join(',') &&
        before!.length == after.length &&
        List.generate(
          after.length,
          (i) => (after[i] - before[i]).distance,
        ).every((distance) => distance <= .018);
    _count = steady ? _count + 1 : 1;
    _previous = current;
    return _count >= requiredFrames;
  }
}

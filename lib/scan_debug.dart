import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'engine.dart';

class ScanDebug extends StatelessWidget {
  const ScanDebug({
    super.key,
    required this.reading,
    required this.original,
    required this.templateId,
  });
  final FrameReading reading;
  final Uint8List original;
  final String templateId;

  List<double> xy(Offset p) => [p.dx, p.dy];

  Future<Uint8List?> _overlay() async {
    final source = reading.upright;
    if (source == null) return null;
    final codec = await ui.instantiateImageCodec(source);
    final image = (await codec.getNextFrame()).image;
    codec.dispose();
    final size = Size(image.width.toDouble(), image.height.toDouble());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawImage(image, Offset.zero, Paint());
    _DebugPainter(reading).paint(canvas, size);
    final picture = recorder.endRecording();
    final output = await picture.toImage(image.width, image.height);
    try {
      final png = await output.toByteData(format: ui.ImageByteFormat.png);
      return png?.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
    } finally {
      output.dispose();
      picture.dispose();
      image.dispose();
    }
  }

  Future<void> _save(BuildContext context) async {
    try {
      final archive = Archive();
      void add(String name, Uint8List? bytes) {
        if (bytes != null) {
          archive.addFile(ArchiveFile(name, bytes.length, bytes));
        }
      }

      add('original.jpg', original);
      add('camera-upright.png', reading.upright);
      add('perspective.png', reading.corrected);
      add('qr-roi.png', reading.roi);
      add('overlay.png', await _overlay());
      add(
        'diagnostics.json',
        Uint8List.fromList(
          utf8.encode(
            const JsonEncoder.withIndent('  ').convert({
              'template': templateId,
              'quality': reading.quality,
              'qrDecoded': reading.qr != null,
              'flipped': reading.flipped,
              'uprightPixels': [
                reading.frameSize.width,
                reading.frameSize.height,
              ],
              'detectedMarkersNormalized': reading.markers.map(xy).toList(),
              'paperCornersNormalized': reading.corners.map(xy).toList(),
              'questions': [
                for (var i = 0; i < reading.answers.length; i++)
                  {
                    'number': i + 1,
                    'answerCode': reading.answers[i],
                    'pdfBubbleCenters': reading.paperCenters[i]
                        .map(xy)
                        .toList(),
                    'cameraBubbleCentersNormalized': reading.overlay[i]
                        .map(xy)
                        .toList(),
                    'fillRatio': reading.strengths[i],
                    'confidenceMargin': reading.confidence[i],
                    'localRegistrationCorrelation': reading.registration[i],
                  },
              ],
            }),
          ),
        ),
      );
      final bytes = ZipEncoder().encode(archive);
      if (bytes == null || !context.mounted) return;
      await FilePicker.platform.saveFile(
        fileName: 'bilimomr-scan-diagnostics.zip',
        type: FileType.custom,
        allowedExtensions: ['zip'],
        bytes: Uint8List.fromList(bytes),
      );
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Сканер диагностикасы')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        FilledButton.icon(
          onPressed: () => _save(context),
          icon: const Icon(Icons.archive_outlined),
          label: const Text('ZIP экспорттау'),
        ),
        const SizedBox(height: 8),
        Text(
          'QR: ${reading.qr == null ? 'оқылмады' : 'оқылды'} · '
          '${reading.frameSize.width.toInt()} × ${reading.frameSize.height.toInt()}',
        ),
        const ListTile(title: Text('Original Camera Frame')),
        Image.memory(original),
        if (reading.upright != null) ...[
          const ListTile(title: Text('Detected Markers / AR Overlay')),
          AspectRatio(
            aspectRatio: reading.frameSize.aspectRatio,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.memory(reading.upright!, fit: BoxFit.fill),
                CustomPaint(painter: _DebugPainter(reading)),
              ],
            ),
          ),
        ],
        if (reading.corrected != null) ...[
          const ListTile(title: Text('Perspective Corrected Image')),
          Image.memory(reading.corrected!),
        ],
        if (reading.roi != null) ...[
          const ListTile(title: Text('QR ROI')),
          Center(child: Image.memory(reading.roi!, width: 192)),
        ],
        for (var i = 0; i < reading.answers.length; i++)
          ListTile(
            title: Text('${i + 1}-сұрақ · Fill Ratio / Confidence Score'),
            subtitle: Text(
              '${reading.strengths[i].map((v) => v.toStringAsFixed(2)).join(' / ')} · '
              '${reading.confidence[i].toStringAsFixed(2)}\n'
              'OMR Bubble Coordinates · ${reading.paperCenters[i].map((p) => '(${p.dx.toStringAsFixed(1)}, ${p.dy.toStringAsFixed(1)})').join(' ')}',
            ),
          ),
      ],
    ),
  );
}

class _DebugPainter extends CustomPainter {
  const _DebugPainter(this.reading);
  final FrameReading reading;
  @override
  void paint(Canvas canvas, Size size) {
    Offset toScreen(Offset n) => Offset(n.dx * size.width, n.dy * size.height);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    for (final point in reading.markers) {
      canvas.drawCircle(
        toScreen(point),
        size.width * .012,
        paint..color = Colors.cyanAccent,
      );
    }
    for (var i = 0; i < reading.overlay.length; i++) {
      for (var j = 0; j < reading.overlay[i].length; j++) {
        final answer = reading.answers[i];
        canvas.drawCircle(
          toScreen(reading.overlay[i][j]),
          size.width * .006,
          paint
            ..color = answer == j
                ? Colors.greenAccent
                : answer < -1
                ? Colors.yellowAccent
                : Colors.white70,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DebugPainter oldDelegate) =>
      oldDelegate.reading != reading;
}

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'library.dart';
import 'models.dart';
import 'scanner.dart';
import 'store.dart';

class TemplateLibrary extends StatefulWidget {
  const TemplateLibrary(this.store, {super.key, required this.onChanged});
  final LocalStore store;
  final VoidCallback onChanged;

  @override
  State<TemplateLibrary> createState() => _TemplateLibraryState();
}

class _TemplateLibraryState extends State<TemplateLibrary> {
  late Future<List<SheetTemplate>> _templates = widget.store.templates();

  void _refresh() {
    setState(() => _templates = widget.store.templates());
    widget.onChanged();
  }

  Future<void> _import() async {
    try {
      final file = await pickFile(['json']);
      if (file == null) return;
      final template = SheetTemplate.decode(
        await File(file.path!).readAsString(),
      );
      await widget.store.addTemplate(template);
      if (mounted) _refresh();
    } catch (error) {
      if (mounted) showIssue(context, 'Шаблон импортталмады: $error');
    }
  }

  Future<void> _export(SheetTemplate template) async {
    try {
      final safeName = template.id.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
      await FilePicker.platform.saveFile(
        fileName: '$safeName.json',
        type: FileType.custom,
        allowedExtensions: ['json'],
        bytes: Uint8List.fromList(utf8.encode(jsonEncode(template))),
      );
    } catch (error) {
      if (mounted) showIssue(context, error);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _templates,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Center(child: Text('Шаблондар ашылмады: ${snapshot.error}'));
      }
      if (!snapshot.hasData) {
        return const Center(child: CircularProgressIndicator());
      }
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Wrap(
            spacing: 8,
            children: [
              FilledButton.icon(
                onPressed: () async {
                  final added = await Navigator.push<bool>(
                    context,
                    MaterialPageRoute(
                      builder: (context) => _Designer(widget.store),
                    ),
                  );
                  if (mounted && added == true) _refresh();
                },
                icon: const Icon(Icons.edit_note_outlined),
                label: const Text('Бланк редакторы'),
              ),
              OutlinedButton.icon(
                onPressed: _import,
                icon: const Icon(Icons.file_upload_outlined),
                label: const Text('JSON импорттау'),
              ),
            ],
          ),
          for (final template in snapshot.data!)
            ListTile(
              title: Text(template.title),
              subtitle: Text(
                '${template.rows.length} сұрақ · ${choices.substring(0, template.options)} · v${template.version}',
              ),
              trailing: IconButton(
                tooltip: 'JSON экспорттау',
                onPressed: () => _export(template),
                icon: const Icon(Icons.download_outlined),
              ),
            ),
        ],
      );
    },
  );
}

enum _EditTool { bubble, markers, qr }

class _Designer extends StatefulWidget {
  const _Designer(this.store);
  final LocalStore store;

  @override
  State<_Designer> createState() => _DesignerState();
}

class _DesignerState extends State<_Designer> {
  static const _channel = MethodChannel('kz.bilimomr.mobile/omr');
  final _title = TextEditingController();
  final _subject = TextEditingController();
  final _questionNumber = TextEditingController(text: '1');
  final List<Offset?> _anchors = List.filled(4, null);
  final Map<int, Map<int, Rect>> _rows = {};
  final Map<int, String> _subjects = {};
  List<Rect> _suggestions = [];
  ui.Image? _image;
  Rect? _qr;
  _EditTool _tool = _EditTool.bubble;
  Offset? _dragStart, _dragEnd;
  int _option = 0, _options = 4, _marker = 0;
  bool _working = false;
  String _status = '';
  int get _question => (int.tryParse(_questionNumber.text) ?? 1).clamp(1, 120);
  static const _markers = [
    'Жоғарғы сол',
    'Жоғарғы оң',
    'Төменгі сол',
    'Төменгі оң',
  ];

  @override
  void dispose() {
    _image?.dispose();
    _title.dispose();
    _subject.dispose();
    _questionNumber.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final file = await pickFile(['pdf', 'jpg', 'jpeg', 'png', 'webp']);
      if (file == null || !mounted) return;
      setState(() => _working = true);
      final bytes = file.extension?.toLowerCase() == 'pdf'
          ? await _channel.invokeMethod<Uint8List>('renderPdf', {
              'path': file.path,
            })
          : await File(file.path!).readAsBytes();
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes!);
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      final longest = math.max(descriptor.width, descriptor.height);
      final scale = math.min(1.0, 1600.0 / longest);
      final codec = await descriptor.instantiateCodec(
        targetWidth: (descriptor.width * scale).round(),
        targetHeight: (descriptor.height * scale).round(),
      );
      final frame = await codec.getNextFrame();
      codec.dispose();
      descriptor.dispose();
      buffer.dispose();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      var prepared = frame.image;
      if (file.extension?.toLowerCase() != 'pdf') {
        try {
          final rgba = await prepared.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          final cropped = await _channel.invokeMethod<Uint8List>('cropPage', {
            'rgba': rgba!.buffer.asUint8List(),
            'width': prepared.width,
            'height': prepared.height,
          });
          if (cropped != null) {
            final cropCodec = await ui.instantiateImageCodec(cropped);
            final crop = await cropCodec.getNextFrame();
            cropCodec.dispose();
            prepared.dispose();
            prepared = crop.image;
          }
        } on PlatformException {
          // The unmodified image remains available for a flat, edge-to-edge source.
        }
      }
      if (!mounted) {
        prepared.dispose();
        return;
      }
      _image?.dispose();
      setState(() {
        _image = prepared;
        _rows.clear();
        _subjects.clear();
        _suggestions = [];
        _anchors.fillRange(0, 4, null);
        _qr = null;
        _status = '';
      });
    } catch (error) {
      if (mounted) showIssue(context, error);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _detect() async {
    final image = _image;
    if (image == null || _working) return;
    setState(() => _working = true);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final boxes = await _channel.invokeMethod<Float32List>('findBubbles', {
        'rgba': bytes!.buffer.asUint8List(),
        'width': image.width,
        'height': image.height,
      });
      if (boxes == null) {
        throw const FormatException('Шеңбер іздеу орындалмады.');
      }
      if (mounted) {
        setState(() {
          _suggestions = [
            for (var i = 0; i + 3 < boxes.length; i += 4)
              Rect.fromLTRB(boxes[i], boxes[i + 1], boxes[i + 2], boxes[i + 3]),
          ];
          _status =
              '${_suggestions.length} шеңбер ұсынылды. Қажетін түртіп бекітіңіз.';
        });
      }
    } catch (error) {
      if (mounted) showIssue(context, error);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  void _assign(Rect box) {
    _rows.putIfAbsent(_question, () => {})[_option] = box;
    final subject = _subject.text.trim();
    if (subject.isNotEmpty) _subjects[_question] = subject;
    if (_option < _options - 1) {
      _option++;
    } else if (_question < 120) {
      _questionNumber.text = '${_question + 1}';
      _option = 0;
    }
  }

  void _tap(Offset position) {
    setState(() {
      if (_tool == _EditTool.markers) {
        _anchors[_marker] = position;
        _marker = (_marker + 1) % 4;
      } else if (_tool == _EditTool.bubble) {
        final suggestions = _suggestions.where(
          (box) => box.inflate(.007).contains(position),
        );
        if (suggestions.isNotEmpty) {
          final chosen = suggestions.reduce(
            (a, b) =>
                (a.center - position).distance < (b.center - position).distance
                ? a
                : b,
          );
          _suggestions.remove(chosen);
          _assign(chosen);
        } else {
          _assign(Rect.fromCenter(center: position, width: .021, height: .012));
        }
      }
    });
  }

  void _drag(Offset start, Offset end) {
    final area = Rect.fromPoints(start, end);
    if (area.width < .005 || area.height < .004) return;
    if (_tool == _EditTool.qr) {
      _qr = area;
    } else if (_tool == _EditTool.bubble) {
      _assign(area);
    }
  }

  SheetTemplate _draft() {
    final image = _image;
    if (image == null ||
        _title.text.trim().isEmpty ||
        _anchors.any((p) => p == null) ||
        _rows.isEmpty) {
      throw const FormatException(
        'Атау, бланк суреті, төрт маркер және жауап шеңберлері керек.',
      );
    }
    const width = 595.0;
    final height = width * image.height / image.width;
    final total = _rows.keys.reduce(math.max);
    final ordered = <List<List<double>>>[];
    for (var i = 1; i <= total; i++) {
      final row = _rows[i];
      if (row == null ||
          List.generate(_options, (j) => j).any((j) => !row.containsKey(j))) {
        throw FormatException('$i-сұрақтың барлық шеңберін белгілеңіз.');
      }
      ordered.add([
        for (var j = 0; j < _options; j++)
          [
            row[j]!.left * width,
            row[j]!.top * height,
            row[j]!.right * width,
            row[j]!.bottom * height,
          ],
      ]);
    }
    final qr = _qr;
    return SheetTemplate.fromJson({
      'id': 'custom-${DateTime.now().microsecondsSinceEpoch}',
      'version': 1,
      'title': _title.text.trim(),
      'size': [width, height],
      'anchors': [
        for (final point in _anchors) [point!.dx * width, point.dy * height],
      ],
      'rows': ordered,
      'subjects': [for (var i = 1; i <= total; i++) _subjects[i] ?? 'Жалпы'],
      'qr': qr == null
          ? null
          : [
              qr.left * width,
              qr.top * height,
              qr.right * width,
              qr.bottom * height,
            ],
    });
  }

  Future<void> _test() async {
    try {
      final template = _draft();
      final exam = Exam(
        templateId: template.id,
        title: template.title,
        date: '',
        group: '',
        variant: '1',
        key: List.filled(template.rows.length, null),
        points: List.filled(template.rows.length, 1),
      );
      await Navigator.push<List<int>>(
        context,
        MaterialPageRoute(
          builder: (context) => Scanner(
            store: widget.store,
            template: template,
            exam: exam,
            keyCapture: true,
          ),
        ),
      );
    } catch (error) {
      if (mounted) showIssue(context, error);
    }
  }

  Future<void> _save() async {
    try {
      final template = _draft();
      await widget.store.addTemplate(template);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) showIssue(context, error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return Scaffold(
      appBar: AppBar(title: const Text('Бланк редакторы')),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: image == null || _working ? null : _test,
                  child: const Text('Сынау'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton(
                  onPressed: image == null || _working ? null : _save,
                  child: const Text('Сақтау'),
                ),
              ),
            ],
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          TextField(
            controller: _title,
            decoration: const InputDecoration(labelText: 'Шаблон атауы'),
          ),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton(
                onPressed: _working ? null : _load,
                child: const Text('PDF немесе сурет'),
              ),
              OutlinedButton(
                onPressed: _working || image == null ? null : _detect,
                child: const Text('Шеңберлерді іздеу'),
              ),
            ],
          ),
          if (_working) const LinearProgressIndicator(),
          if (_status.isNotEmpty) Text(_status),
          if (image == null)
            const ListTile(
              title: Text(
                'Парақ шекарасы көрінетін тегіс суретті немесе PDF таңдаңыз.',
              ),
            )
          else ...[
            SegmentedButton<_EditTool>(
              segments: const [
                ButtonSegment(value: _EditTool.bubble, label: Text('Шеңбер')),
                ButtonSegment(value: _EditTool.markers, label: Text('Маркер')),
                ButtonSegment(value: _EditTool.qr, label: Text('QR аймағы')),
              ],
              selected: {_tool},
              onSelectionChanged: (value) =>
                  setState(() => _tool = value.single),
            ),
            if (_tool == _EditTool.markers)
              DropdownButton<int>(
                value: _marker,
                items: [
                  for (var i = 0; i < 4; i++)
                    DropdownMenuItem(value: i, child: Text(_markers[i])),
                ],
                onChanged: (marker) => setState(() => _marker = marker!),
              ),
            if (_tool == _EditTool.bubble) ...[
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _questionNumber,
                      keyboardType: TextInputType.number,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(labelText: 'Сұрақ №'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  DropdownButton<int>(
                    value: _options,
                    items: const [
                      DropdownMenuItem(value: 4, child: Text('ABCD')),
                      DropdownMenuItem(value: 5, child: Text('ABCDE')),
                    ],
                    onChanged: (value) => setState(() {
                      _options = value!;
                      _option = math.min(_option, _options - 1);
                    }),
                  ),
                  const SizedBox(width: 8),
                  DropdownButton<int>(
                    value: _option,
                    items: [
                      for (var i = 0; i < _options; i++)
                        DropdownMenuItem(value: i, child: Text(choices[i])),
                    ],
                    onChanged: (value) => setState(() => _option = value!),
                  ),
                ],
              ),
              TextField(
                controller: _subject,
                decoration: const InputDecoration(labelText: 'Пән блогы'),
                onSubmitted: (name) =>
                    setState(() => _subjects[_question] = name.trim()),
              ),
            ],
            Wrap(
              spacing: 8,
              children: [
                if (_tool == _EditTool.bubble)
                  TextButton(
                    onPressed: () =>
                        setState(() => _rows[_question]?.remove(_option)),
                    child: const Text('Таңдалған шеңберді өшіру'),
                  ),
                if (_tool == _EditTool.bubble && _suggestions.isNotEmpty)
                  TextButton(
                    onPressed: () => setState(_suggestions.clear),
                    child: const Text('Ұсыныстарды тазалау'),
                  ),
                if (_tool == _EditTool.qr && _qr != null)
                  TextButton(
                    onPressed: () => setState(() => _qr = null),
                    child: const Text('QR аймағын өшіру'),
                  ),
              ],
            ),
            AspectRatio(
              aspectRatio: image.width / image.height,
              child: LayoutBuilder(
                builder: (context, box) {
                  Offset norm(Offset p) => Offset(
                    (p.dx / box.maxWidth).clamp(0, .999),
                    (p.dy / box.maxHeight).clamp(0, .999),
                  );
                  return GestureDetector(
                    onTapUp: (tap) => _tap(norm(tap.localPosition)),
                    onPanStart: (pan) => setState(
                      () => _dragStart = _dragEnd = norm(pan.localPosition),
                    ),
                    onPanUpdate: (pan) =>
                        setState(() => _dragEnd = norm(pan.localPosition)),
                    onPanEnd: (_) => setState(() {
                      if (_dragStart != null && _dragEnd != null) {
                        _drag(_dragStart!, _dragEnd!);
                      }
                      _dragStart = _dragEnd = null;
                    }),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        RawImage(image: image, fit: BoxFit.fill),
                        CustomPaint(
                          painter: _LayoutPainter(
                            _anchors,
                            _rows,
                            _suggestions,
                            _qr,
                            _dragStart == null
                                ? null
                                : Rect.fromPoints(_dragStart!, _dragEnd!),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _LayoutPainter extends CustomPainter {
  const _LayoutPainter(
    this.anchors,
    this.rows,
    this.suggestions,
    this.qr,
    this.drag,
  );
  final List<Offset?> anchors;
  final Map<int, Map<int, Rect>> rows;
  final List<Rect> suggestions;
  final Rect? qr, drag;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    Offset point(Offset p) => Offset(p.dx * size.width, p.dy * size.height);
    Rect box(Rect r) => Rect.fromPoints(point(r.topLeft), point(r.bottomRight));
    for (final proposal in suggestions) {
      canvas.drawOval(box(proposal), paint..color = Colors.orange);
    }
    for (final row in rows.entries) {
      for (final cell in row.value.entries) {
        final bounds = box(cell.value);
        canvas.drawOval(bounds, paint..color = Colors.teal);
        if (cell.key == 0) {
          final label = TextPainter(
            text: TextSpan(
              text: '${row.key}',
              style: const TextStyle(color: Colors.teal, fontSize: 9),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          label.paint(
            canvas,
            bounds.centerLeft.translate(-label.width - 2, -5),
          );
        }
      }
    }
    for (final anchor in anchors.whereType<Offset>()) {
      canvas.drawCircle(point(anchor), 5, paint..color = Colors.indigo);
    }
    if (qr != null) canvas.drawRect(box(qr!), paint..color = Colors.purple);
    if (drag != null) {
      canvas.drawRect(box(drag!), paint..color = Colors.tealAccent);
    }
  }

  @override
  bool shouldRepaint(_LayoutPainter oldDelegate) => true;
}

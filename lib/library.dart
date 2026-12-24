import 'dart:convert';
import 'dart:io';

import 'package:csv/csv.dart';
import 'package:excel/excel.dart' as xlsx;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'models.dart';
import 'scanner.dart';
import 'store.dart';

Future<PlatformFile?> pickFile(List<String> extensions) async {
  final selection = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: extensions,
  );
  if (selection == null) return null;
  final file = selection.files.single;
  if (file.size < 1 || file.size > 40 * 1024 * 1024 || file.path == null) {
    throw const FormatException(
      'Файл бос, қолжетімсіз немесе 40 МБ-тан үлкен.',
    );
  }
  return file;
}

void showIssue(BuildContext context, Object message) {
  ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text('$message')));
}

Future<List<List<String>>> tableFile(PlatformFile file) async {
  final bytes = await File(file.path!).readAsBytes();
  if (file.extension?.toLowerCase() == 'xlsx') {
    final book = xlsx.Excel.decodeBytes(bytes);
    return book.tables.values.first.rows
        .map(
          (row) =>
              row.map((cell) => cell?.value?.toString().trim() ?? '').toList(),
        )
        .toList();
  }
  final text = utf8
      .decode(bytes)
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n');
  final separator = text.split('\n').first.contains(';') ? ';' : ',';
  return CsvToListConverter(
        eol: '\n',
        fieldDelimiter: separator,
        shouldParseNumbers: false,
      )
      .convert(text)
      .map((row) => row.map((cell) => cell.toString().trim()).toList())
      .toList();
}

class ExamEditor extends StatefulWidget {
  const ExamEditor({super.key, required this.store, required this.templates});
  final LocalStore store;
  final List<SheetTemplate> templates;

  @override
  State<ExamEditor> createState() => _ExamEditorState();
}

class _ExamEditorState extends State<ExamEditor> {
  final _title = TextEditingController();
  final _class = TextEditingController();
  final _variant = TextEditingController(text: '1');
  final _defaultPoints = TextEditingController(text: '1');
  late SheetTemplate _template = widget.templates.firstWhere(
    (t) => t.id == 'mobile-20',
  );
  late List<int?> _key = List.filled(_template.rows.length, null);
  late List<double?> _weight = List.filled(_key.length, null);
  DateTime _date = DateTime.now();
  bool _saving = false;

  String? get date => MaterialLocalizations.of(context).formatShortDate(_date);

  @override
  void dispose() {
    for (final controller in [_title, _class, _variant, _defaultPoints]) {
      controller.dispose();
    }
    super.dispose();
  }

  Exam _draft() {
    final points = double.tryParse(_defaultPoints.text.replaceAll(',', '.'));
    if (points == null || !points.isFinite || points <= 0 || points > 10000) {
      throw const FormatException(
        'Сұрақ баллы 0 мен 10000 аралығында болуы керек.',
      );
    }
    return Exam(
      templateId: _template.id,
      title: _title.text.trim(),
      date: _date.toIso8601String().split('T').first,
      group: _class.text.trim(),
      variant: _variant.text.trim(),
      key: List.of(_key),
      points: _weight.map((value) => value ?? points).toList(),
    );
  }

  void _resize(int count, {required bool clear}) {
    _key = List.generate(
      count,
      (i) => !clear && i < _key.length ? _key[i] : null,
    );
    _weight = List.generate(
      count,
      (i) => !clear && i < _weight.length ? _weight[i] : null,
    );
  }

  Future<void> _importKey() async {
    try {
      final file = await pickFile(['xlsx', 'csv', 'json']);
      if (file == null) return;
      final Map<int, (int, double?)> imported = {};
      void record(int index, Object? answer, Object? weight) {
        final letter = answer.toString().trim().toUpperCase();
        final value = choices.indexOf(letter);
        final points = weight == null || weight.toString().trim().isEmpty
            ? null
            : double.tryParse(weight.toString().replaceAll(',', '.'));
        if (index < 0 ||
            index >= _key.length ||
            imported.containsKey(index) ||
            letter.length != 1 ||
            value < 0 ||
            value >= _template.options ||
            (weight != null &&
                weight.toString().trim().isNotEmpty &&
                (points == null ||
                    !points.isFinite ||
                    points <= 0 ||
                    points > 10000))) {
          throw FormatException(
            '${index + 1}-сұрақтың жауабы немесе баллы жарамсыз.',
          );
        }
        imported[index] = (value, points);
      }

      if (file.extension?.toLowerCase() == 'json') {
        final raw = jsonDecode(await File(file.path!).readAsString());
        final entries = raw is List ? raw : (raw as Map)['answers'] as List;
        for (var i = 0; i < entries.length; i++) {
          final entry = entries[i];
          if (entry is Map) {
            record(
              (entry['number'] as int? ?? i + 1) - 1,
              entry['answer'],
              entry['points'],
            );
          } else {
            record(i, entry, null);
          }
        }
      } else {
        final rows = await tableFile(file);
        for (final row in rows) {
          if (row.isEmpty || row.every((cell) => cell.isEmpty)) continue;
          if ([
            'number',
            'question',
            'сұрақ',
            '№',
          ].contains(row.first.toLowerCase())) {
            continue;
          }
          final number = int.tryParse(row.first);
          if (number == null || row.length < 2) {
            throw const FormatException(
              'Кестеде сұрақ нөмірі, жауап және қажет болса балл болуы керек.',
            );
          }
          record(number - 1, row[1], row.length > 2 ? row[2] : null);
        }
      }
      if (imported.length != _key.length) {
        throw const FormatException('Кілтте барлық сұрақ болуы керек.');
      }
      if (!mounted) return;
      setState(() {
        for (final entry in imported.entries) {
          _key[entry.key] = entry.value.$1;
          _weight[entry.key] = entry.value.$2;
        }
      });
    } catch (error) {
      if (mounted) showIssue(context, error);
    }
  }

  Future<void> _cameraKey() async {
    try {
      final exam = _draft();
      final reading = await Navigator.push<List<int>>(
        context,
        MaterialPageRoute(
          builder: (context) => Scanner(
            store: widget.store,
            template: _template,
            exam: exam,
            keyCapture: true,
          ),
        ),
      );
      if (mounted && reading != null) {
        setState(() => _key = List<int?>.of(reading));
      }
    } catch (error) {
      if (mounted) showIssue(context, error);
    }
  }

  Future<void> _preview() async {
    try {
      final exam = _draft();
      if (exam.title.isEmpty || exam.variant.isEmpty) {
        throw const FormatException('Тест атауы мен нұсқасын енгізіңіз.');
      }
      if (exam.key.any((answer) => answer != null) && !exam.hasKey) {
        throw const FormatException(
          'Кілтті түгел толтырыңыз немесе барлық жауапты бос қалдырыңыз.',
        );
      }
      final accepted = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Тесті алдын ала тексеру'),
          content: SizedBox(
            width: 380,
            child: ListView(
              shrinkWrap: true,
              children: [
                Text(
                  '${exam.title} · ${exam.count} сұрақ · Нұсқа ${exam.variant}',
                ),
                const SizedBox(height: 10),
                if (!exam.hasKey)
                  const Text('Жауап кілті жоқ. Балл есептелмейді.'),
                if (exam.hasKey)
                  for (var i = 0; i < exam.count; i++)
                    Text(
                      '${i + 1}. ${choices[exam.key[i]!]} · ${exam.points[i]} балл',
                    ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Өңдеу'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Сақтау'),
            ),
          ],
        ),
      );
      if (accepted != true || !mounted) return;
      setState(() => _saving = true);
      await widget.store.addExam(exam);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) {
        setState(() => _saving = false);
        showIssue(context, error);
      }
    }
  }

  Future<void> _points(int row) async {
    final field = TextEditingController(
      text: _weight[row]?.toString() ?? _defaultPoints.text,
    );
    final value = await showDialog<double>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('${row + 1}-сұрақтың баллы'),
        content: TextField(
          controller: field,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
        ),
        actions: [
          FilledButton(
            onPressed: () {
              final points = double.tryParse(field.text.replaceAll(',', '.'));
              if (points != null &&
                  points.isFinite &&
                  points > 0 &&
                  points <= 10000) {
                Navigator.pop(context, points);
              }
            },
            child: const Text('Қолдану'),
          ),
        ],
      ),
    );
    field.dispose();
    if (mounted && value != null) setState(() => _weight[row] = value);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Жаңа тест')),
    bottomNavigationBar: SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: FilledButton(
          onPressed: _saving ? null : _preview,
          child: const Text('Алдын ала тексеру'),
        ),
      ),
    ),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        TextField(
          controller: _title,
          decoration: const InputDecoration(labelText: 'Тест атауы'),
        ),
        TextField(
          controller: _class,
          decoration: const InputDecoration(labelText: 'Сынып'),
        ),
        TextField(
          controller: _variant,
          decoration: const InputDecoration(labelText: 'Нұсқа'),
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.calendar_today_outlined),
          title: Text(date!),
          onTap: () async {
            final selected = await showDatePicker(
              context: context,
              initialDate: _date,
              firstDate: DateTime(2000),
              lastDate: DateTime(2100),
            );
            if (mounted && selected != null) setState(() => _date = selected);
          },
        ),
        DropdownButtonFormField<String>(
          initialValue: _template.id,
          isExpanded: true,
          decoration: const InputDecoration(labelText: 'Бланк шаблоны'),
          items: widget.templates
              .map((t) => DropdownMenuItem(value: t.id, child: Text(t.title)))
              .toList(),
          onChanged: (id) => setState(() {
            _template = widget.templates.firstWhere((t) => t.id == id);
            _resize(_template.rows.length, clear: true);
          }),
        ),
        if (_template.mustReadQr)
          DropdownButtonFormField<int>(
            key: ValueKey(_template.id),
            initialValue: _key.length,
            decoration: const InputDecoration(labelText: 'Сұрақ саны'),
            items: [
              for (var count = 1; count <= _template.rows.length; count++)
                DropdownMenuItem(value: count, child: Text('$count')),
            ],
            onChanged: (count) => setState(() => _resize(count!, clear: false)),
          ),
        TextField(
          controller: _defaultPoints,
          decoration: const InputDecoration(
            labelText: 'Әдепкі балл (әр сұраққа)',
          ),
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
        ),
        const SizedBox(height: 16),
        Text('Жауап кілті', style: Theme.of(context).textTheme.titleLarge),
        Wrap(
          spacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: _importKey,
              icon: const Icon(Icons.upload_file),
              label: const Text('Excel / CSV / JSON'),
            ),
            OutlinedButton.icon(
              onPressed: _cameraKey,
              icon: const Icon(Icons.camera_alt_outlined),
              label: const Text('Камера'),
            ),
            TextButton(
              onPressed: () =>
                  setState(() => _resize(_key.length, clear: true)),
              child: const Text('Тазалау'),
            ),
          ],
        ),
        for (var i = 0; i < _key.length; i++)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Text('${i + 1}'),
            title: Text(_template.subjects[i]),
            subtitle: Wrap(
              spacing: 5,
              children: [
                for (var option = 0; option < _template.options; option++)
                  ChoiceChip(
                    label: Text(choices[option]),
                    selected: _key[i] == option,
                    onSelected: (enabled) =>
                        setState(() => _key[i] = enabled ? option : null),
                  ),
              ],
            ),
            trailing: TextButton(
              onPressed: () => _points(i),
              child: Text(_weight[i]?.toString() ?? 'Балл'),
            ),
          ),
      ],
    ),
  );
}

class RosterPage extends StatefulWidget {
  const RosterPage(this.store, {super.key});
  final LocalStore store;

  @override
  State<RosterPage> createState() => _RosterPageState();
}

class _RosterPageState extends State<RosterPage> {
  late Future<List<Student>> _students = widget.store.students();
  String _query = '';
  String? _class;

  Future<void> _add() async {
    final id = TextEditingController();
    final name = TextEditingController();
    final grade = TextEditingController();
    final student = await showDialog<Student>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Жаңа оқушы'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: id,
              decoration: const InputDecoration(labelText: 'Бірегей ID'),
            ),
            TextField(
              controller: name,
              decoration: const InputDecoration(labelText: 'Аты-жөні'),
            ),
            TextField(
              controller: grade,
              decoration: const InputDecoration(labelText: 'Сынып'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Жабу'),
          ),
          FilledButton(
            onPressed: () {
              final values = [
                id.text.trim(),
                name.text.trim(),
                grade.text.trim(),
              ];
              if (values.every((field) => field.isNotEmpty)) {
                Navigator.pop(
                  context,
                  Student(values[0], values[1], values[2]),
                );
              }
            },
            child: const Text('Қосу'),
          ),
        ],
      ),
    );
    for (final controller in [id, name, grade]) {
      controller.dispose();
    }
    if (student != null) await _save([student]);
  }

  Future<void> _save(
    List<Student> students, {
    Map<String, String> sheetTokens = const {},
  }) async {
    try {
      await widget.store.addStudents(students, sheetTokens: sheetTokens);
      if (mounted) setState(() => _students = widget.store.students());
    } catch (error) {
      if (mounted) showIssue(context, 'Оқушылар қосылмады: $error');
    }
  }

  Future<void> _import() async {
    try {
      final file = await pickFile(['xlsx', 'csv']);
      if (file == null) return;
      final rows = await tableFile(file);
      final students = <Student>[];
      final sheetTokens = <String, String>{};
      for (final row in rows) {
        if (row.every((cell) => cell.isEmpty)) continue;
        if (['id', 'оқушы id'].contains(row.first.toLowerCase())) continue;
        if (row.length < 3 || row.take(3).any((field) => field.isEmpty)) {
          throw const FormatException('Кесте бағандары: ID, аты-жөні, сынып.');
        }
        students.add(Student(row[0], row[1], row[2]));
        if (row.length > 3 && row[3].isNotEmpty) {
          final token = legacySheetToken(row[3]);
          if (token == null || sheetTokens.containsKey(token)) {
            throw const FormatException(
              'Төртінші бағанда бірегей BOMR1 QR мәні болуы керек.',
            );
          }
          sheetTokens[token] = row[0];
        }
      }
      if (students.isEmpty || !mounted) return;
      final okay = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('${students.length} оқушыны импорттау'),
          content: Text(
            students
                .take(8)
                .map((s) => '${s.id} · ${s.name} · ${s.group}')
                .join('\n'),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Импорттау'),
            ),
          ],
        ),
      );
      if (okay == true) await _save(students, sheetTokens: sheetTokens);
    } catch (error) {
      if (mounted) showIssue(context, error);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _students,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Center(child: Text('Оқушылар ашылмады: ${snapshot.error}'));
      }
      if (!snapshot.hasData) {
        return const Center(child: CircularProgressIndicator());
      }
      final students = snapshot.data!;
      final classes = students.map((s) => s.group).toSet().toList()..sort();
      final visible = students.where(
        (s) =>
            (_class == null || s.group == _class) &&
            '${s.name} ${s.id}'.toLowerCase().contains(_query),
      );
      return ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Wrap(
            spacing: 8,
            children: [
              FilledButton.icon(
                onPressed: _add,
                icon: const Icon(Icons.person_add_outlined),
                label: const Text('Оқушы қосу'),
              ),
              OutlinedButton.icon(
                onPressed: _import,
                icon: const Icon(Icons.upload_file),
                label: const Text('Excel импорттау'),
              ),
            ],
          ),
          TextField(
            onChanged: (query) =>
                setState(() => _query = query.trim().toLowerCase()),
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              labelText: 'Аты немесе ID',
            ),
          ),
          DropdownButtonFormField<String>(
            initialValue: _class,
            decoration: const InputDecoration(labelText: 'Сынып'),
            items: [
              const DropdownMenuItem(value: null, child: Text('Барлық сынып')),
              for (final grade in classes)
                DropdownMenuItem(value: grade, child: Text(grade)),
            ],
            onChanged: (grade) => setState(() => _class = grade),
          ),
          if (visible.isEmpty) const ListTile(title: Text('Оқушы табылмады')),
          for (final student in visible)
            ListTile(
              title: Text(student.name),
              subtitle: Text('${student.group} · ${student.id}'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push<void>(
                context,
                MaterialPageRoute(
                  builder: (context) => Scaffold(
                    appBar: AppBar(title: Text(student.name)),
                    body: ResultsPage(widget.store, student: student),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}

class ResultsPage extends StatefulWidget {
  const ResultsPage(this.store, {super.key, this.student});
  final LocalStore store;
  final Student? student;

  @override
  State<ResultsPage> createState() => _ResultsPageState();
}

class _ResultsPageState extends State<ResultsPage> {
  late Future<List<Map<String, Object?>>> _results = widget.store.results(
    widget.student?.id,
  );
  bool _reviewOnly = false;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _results,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return Center(child: Text('Нәтижелер ашылмады: ${snapshot.error}'));
      }
      if (!snapshot.hasData) {
        return const Center(child: CircularProgressIndicator());
      }
      final rows = snapshot.data!.where(
        (row) => !_reviewOnly || row['pending'] == 1,
      );
      return ListView(
        padding: const EdgeInsets.all(12),
        children: [
          FilterChip(
            label: const Text('Тексеруді қажет етеді'),
            selected: _reviewOnly,
            onSelected: (value) => setState(() => _reviewOnly = value),
          ),
          if (rows.isEmpty) const ListTile(title: Text('Нәтиже жоқ')),
          for (final row in rows)
            ListTile(
              leading: Icon(
                row['pending'] == 1 ? Icons.flag_outlined : Icons.task_alt,
              ),
              title: Text('${row['student_name']} · ${row['title']}'),
              subtitle: Text(
                'Нұсқа ${row['variant']} · ${row['attempt']}-тапсыру · '
                '${row['pending'] == 1 ? 'Тексерілуде' : (row['scanned_at'] as String).split('T').first}',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                await Navigator.push<void>(
                  context,
                  MaterialPageRoute(
                    builder: (context) => _Review(widget.store, row),
                  ),
                );
                if (mounted) {
                  setState(
                    () => _results = widget.store.results(widget.student?.id),
                  );
                }
              },
            ),
        ],
      );
    },
  );
}

class _Review extends StatefulWidget {
  const _Review(this.store, this.result);
  final LocalStore store;
  final Map<String, Object?> result;

  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> {
  late final _options = SheetTemplate.decode(
    widget.result['template_json'] as String,
  ).options;
  late final _exam = Exam.fromMap({
    ...widget.result,
    'id': widget.result['exam_id'],
  });
  late final _original =
      (jsonDecode(widget.result['original_json'] as String) as List)
          .cast<int>();
  late final _answers =
      (jsonDecode(widget.result['answers_json'] as String) as List).cast<int>();

  @override
  Widget build(BuildContext context) {
    final score = Score(_exam, _answers);
    return Scaffold(
      appBar: AppBar(title: Text(widget.result['student_name'] as String)),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: FilledButton(
            onPressed: () async {
              await widget.store.review(widget.result['id'] as int, _answers);
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('Тексеруді сақтау'),
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text(_exam.title, style: Theme.of(context).textTheme.titleLarge),
          Text(
            score.earned == null
                ? 'Жауап кілті жоқ'
                : '${score.review > 0 ? 'Алдын ала балл: ' : 'Балл: '}${score.earned} / ${score.maximum}',
          ),
          Text('Бос ${score.empty} · Тексерілмеген ${score.review}'),
          for (var i = 0; i < _answers.length; i++)
            ListTile(
              title: Text('${i + 1}. ${answerLabel(_answers[i])}'),
              subtitle: Text(
                'Бастапқы: ${answerLabel(_original[i])}${_exam.hasKey ? ' · Кілт: ${choices[_exam.key[i]!]}' : ''}',
              ),
              trailing: PopupMenuButton<int>(
                tooltip: 'Жауапты өзгерту',
                onSelected: (value) => setState(() => _answers[i] = value),
                itemBuilder: (context) => [
                  const PopupMenuItem(value: blank, child: Text('Бос')),
                  for (var letter = 0; letter < _options; letter++)
                    PopupMenuItem(value: letter, child: Text(choices[letter])),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

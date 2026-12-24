import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

const choices = 'ABCDE';
const blank = -1, uncertain = -2, multiple = -3, corrected = -4;

enum OmrMode { native, alternative, hybrid }

String answerLabel(int answer) => switch (answer) {
  blank => 'Бос',
  uncertain => 'Күмәнді',
  multiple => 'Бірнеше жауап',
  corrected => 'Түзетілген болуы мүмкін',
  _ => choices[answer],
};

class SheetTemplate {
  const SheetTemplate({
    required this.id,
    required this.title,
    required this.version,
    required this.size,
    required this.anchors,
    required this.rows,
    required this.subjects,
    this.qr,
    this.dayOne = false,
    this.mustReadQr = false,
  });

  final String id, title;
  final int version;
  final Size size;
  final List<Offset> anchors;
  final List<List<Rect>> rows;
  final List<String> subjects;
  final Rect? qr;
  final bool dayOne, mustReadQr;

  int get options => rows.first.length;

  factory SheetTemplate.fromJson(Map<String, dynamic> json) {
    final dimensions = (json['size'] as List).cast<num>();
    final anchors = (json['anchors'] as List).map((p) {
      final values = (p as List).cast<num>();
      return Offset(values[0].toDouble(), values[1].toDouble());
    }).toList();
    Rect box(Object? value) {
      final a = (value as List).cast<num>();
      return Rect.fromLTRB(
        a[0].toDouble(),
        a[1].toDouble(),
        a[2].toDouble(),
        a[3].toDouble(),
      );
    }

    final rows = (json['rows'] as List)
        .map((row) => (row as List).map(box).toList())
        .toList();
    final size = Size(dimensions[0].toDouble(), dimensions[1].toDouble());
    final qr = json['qr'] == null ? null : box(json['qr']);
    final id = json['id'] as String;
    final title = json['title'] as String;
    final version = json['version'] as int;
    final subjects = (json['subjects'] as List).cast<String>();
    bool pointValid(Offset p) =>
        p.isFinite &&
        p.dx >= 0 &&
        p.dy >= 0 &&
        p.dx < size.width &&
        p.dy < size.height;
    bool boxValid(Rect r) =>
        pointValid(r.topLeft) &&
        pointValid(r.bottomRight) &&
        r.width >= 3 &&
        r.height >= 3;
    if (id.isEmpty ||
        title.trim().isEmpty ||
        version < 1 ||
        !size.isFinite ||
        size.width < 100 ||
        size.height < 100 ||
        size.width > 2000 ||
        size.height > 2000 ||
        anchors.length != 4 ||
        anchors.any((p) => !pointValid(p)) ||
        anchors[0].dx >= anchors[1].dx ||
        anchors[2].dx >= anchors[3].dx ||
        anchors[0].dy >= anchors[2].dy ||
        anchors[1].dy >= anchors[3].dy ||
        rows.isEmpty ||
        rows.length > 120 ||
        ![4, 5].contains(rows.first.length) ||
        rows.any(
          (row) =>
              row.length != rows.first.length || row.any((r) => !boxValid(r)),
        ) ||
        subjects.length != rows.length ||
        (qr != null && !boxValid(qr)) ||
        (json['mustReadQr'] == true && qr == null)) {
      throw const FormatException(
        'Шаблон өлшемдері немесе координаттары жарамсыз.',
      );
    }
    return SheetTemplate(
      id: id,
      title: title,
      version: version,
      size: size,
      anchors: anchors,
      qr: qr,
      rows: rows,
      subjects: subjects,
      dayOne: json['dayOne'] == true,
      mustReadQr: json['mustReadQr'] == true,
    );
  }

  static SheetTemplate decode(String raw) =>
      SheetTemplate.fromJson(jsonDecode(raw) as Map<String, dynamic>);

  Map<String, dynamic> toJson() {
    List<double> bounds(Rect r) => [r.left, r.top, r.right, r.bottom];
    return {
      'id': id,
      'version': version,
      'title': title,
      'size': [size.width, size.height],
      'anchors': anchors.map((p) => [p.dx, p.dy]).toList(),
      'qr': qr == null ? null : bounds(qr!),
      'rows': rows.map((row) => row.map(bounds).toList()).toList(),
      'subjects': subjects,
      'dayOne': dayOne,
      'mustReadQr': mustReadQr,
    };
  }

  Float32List geometry(int questionCount) {
    const scale = 3.0;
    final region = qr;
    return Float32List.fromList([
      (size.width * scale).roundToDouble(),
      (size.height * scale).roundToDouble(),
      dayOne ? 1 : 0,
      for (final p in anchors) ...[p.dx * scale, p.dy * scale],
      if (region == null) ...[
        0,
        0,
        0,
        0,
      ] else ...[
        region.left * scale,
        region.top * scale,
        region.width * scale,
        region.height * scale,
      ],
      for (final row in rows.take(questionCount))
        for (final box in row) ...[
          box.left * scale,
          box.top * scale,
          box.width * scale,
          box.height * scale,
        ],
    ]);
  }
}

class Student {
  const Student(this.id, this.name, this.group);
  final String id, name, group;
  Map<String, Object?> toMap() => {'id': id, 'name': name, 'class': group};
  factory Student.fromMap(Map<String, Object?> map) => Student(
    map['id'] as String,
    map['name'] as String,
    map['class'] as String,
  );
}

class Exam {
  const Exam({
    this.id,
    required this.templateId,
    required this.title,
    required this.date,
    required this.group,
    required this.variant,
    required this.key,
    required this.points,
  });
  final int? id;
  final String templateId, title, date, group, variant;
  final List<int?> key;
  final List<double> points;
  int get count => points.length;
  bool get hasKey =>
      key.length == count && key.every((answer) => answer != null);

  Map<String, Object?> toMap() => {
    'template_id': templateId,
    'title': title,
    'date': date,
    'class': group,
    'variant': variant,
    'key_json': jsonEncode(key),
    'points_json': jsonEncode(points),
  };
  factory Exam.fromMap(Map<String, Object?> map) => Exam(
    id: map['id'] as int,
    templateId: map['template_id'] as String,
    title: map['title'] as String,
    date: map['date'] as String,
    group: map['class'] as String,
    variant: map['variant'] as String,
    key: (jsonDecode(map['key_json'] as String) as List).cast<int?>(),
    points: (jsonDecode(map['points_json'] as String) as List)
        .map((n) => (n as num).toDouble())
        .toList(),
  );
}

class Score {
  Score(Exam exam, List<int> answers) {
    if (exam.hasKey) {
      maximum = exam.points.fold<double>(0, (a, b) => a + b);
      earned = 0;
    }
    for (var i = 0; i < answers.length; i++) {
      if (answers[i] == blank) {
        empty++;
      } else if (answers[i] < blank) {
        review++;
      } else if (exam.hasKey) {
        if (answers[i] == exam.key[i]) {
          correct++;
          earned = earned! + exam.points[i];
        } else {
          wrong++;
        }
      }
    }
  }
  double? earned, maximum;
  int correct = 0, wrong = 0, empty = 0, review = 0;
  double? get percent =>
      maximum == null || maximum == 0 ? null : earned! * 100 / maximum!;
}

String? legacySheetToken(String? raw) {
  if (raw == null || !RegExp(r'^BOMR1:[0-9a-fA-F]{32}$').hasMatch(raw)) {
    return null;
  }
  return raw.substring(6).toLowerCase();
}

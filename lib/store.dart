import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite/sqflite.dart';

import 'models.dart';

class LocalStore {
  LocalStore(this.db);
  final Database db;

  static Future<LocalStore> open() async {
    final db = await openDatabase(
      path.join(await getDatabasesPath(), 'bilimomr-mobile.sqlite'),
      version: 1,
      onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
      onCreate: (db, _) async {
        await db.execute(
          'CREATE TABLE templates (id TEXT PRIMARY KEY, json TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE students (id TEXT PRIMARY KEY, name TEXT NOT NULL, class TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE exams (id INTEGER PRIMARY KEY, template_id TEXT NOT NULL REFERENCES templates(id), '
          'title TEXT NOT NULL, date TEXT NOT NULL, class TEXT NOT NULL, variant TEXT NOT NULL, '
          'key_json TEXT NOT NULL, points_json TEXT NOT NULL)',
        );
        await db.execute(
          'CREATE TABLE sheet_links (token TEXT PRIMARY KEY, student_id TEXT NOT NULL REFERENCES students(id), '
          'exam_id INTEGER REFERENCES exams(id))',
        );
        await db.execute(
          'CREATE TABLE results (id INTEGER PRIMARY KEY, exam_id INTEGER NOT NULL REFERENCES exams(id), '
          'student_id TEXT NOT NULL REFERENCES students(id), token TEXT, attempt INTEGER NOT NULL, '
          'original_json TEXT NOT NULL, answers_json TEXT NOT NULL, pending INTEGER NOT NULL, scanned_at TEXT NOT NULL, '
          'UNIQUE(exam_id, student_id, attempt))',
        );
        await db.execute('CREATE INDEX result_tokens ON results(token)');
        final batch = db.batch();
        for (final file in [
          'nis-kz',
          'nis-ru',
          'nis-day1',
          'mobile-20',
          'mobile-40',
          'mobile-50',
          'mobile-60',
          'mobile-80',
          'mobile-100',
          'mobile-20-abcde',
          'mobile-40-abcde',
          'mobile-50-abcde',
          'mobile-60-abcde',
          'mobile-80-abcde',
          'mobile-100-abcde',
        ]) {
          final raw = await rootBundle.loadString(
            'assets/templates/$file.json',
          );
          final template = SheetTemplate.decode(raw);
          batch.insert('templates', {'id': template.id, 'json': raw});
        }
        await batch.commit(noResult: true);
      },
    );
    return LocalStore(db);
  }

  Future<List<SheetTemplate>> templates() async => (await db.query(
    'templates',
    orderBy: 'id',
  )).map((row) => SheetTemplate.decode(row['json'] as String)).toList();

  Future<void> addTemplate(SheetTemplate template) async {
    await db.insert('templates', {
      'id': template.id,
      'json': jsonEncode(template),
    });
  }

  Future<List<Student>> students() async => (await db.query(
    'students',
    orderBy: 'class, name COLLATE NOCASE',
  )).map(Student.fromMap).toList();

  Future<void> addStudents(
    List<Student> students, {
    Map<String, String> sheetTokens = const {},
  }) async {
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final student in students) {
        batch.insert('students', student.toMap());
      }
      for (final link in sheetTokens.entries) {
        batch.insert('sheet_links', {
          'token': link.key,
          'student_id': link.value,
        });
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<Exam>> exams() async => (await db.query(
    'exams',
    orderBy: 'date DESC, id DESC',
  )).map(Exam.fromMap).toList();

  Future<void> addExam(Exam exam) async => db.insert('exams', exam.toMap());

  Future<Student?> linkedStudent(String token, int examId) async {
    final rows = await db.rawQuery(
      'SELECT students.* FROM sheet_links JOIN students ON students.id = student_id JOIN templates ON templates.id = exams.template_id '
      'WHERE token = ? AND (exam_id IS NULL OR exam_id = ?)',
      [token, examId],
    );
    return rows.isEmpty ? null : Student.fromMap(rows.first);
  }

  Future<bool> tokenBelongsToOtherExam(String? token, int examId) async {
    if (token == null) return false;
    return (await db.query(
      'sheet_links',
      columns: ['exam_id'],
      where: 'token = ? AND exam_id IS NOT NULL AND exam_id <> ?',
      whereArgs: [token, examId],
    )).isNotEmpty;
  }

  Future<List<Map<String, Object?>>> results([
    String? studentId,
  ]) async => db.rawQuery(
    'SELECT results.*, exams.title, exams."class", exams.variant, exams.points_json, exams.key_json, '
    'exams.template_id, exams.date, students.name AS student_name, students."class" AS student_class, templates.json AS template_json '
    'FROM results JOIN exams ON exams.id = exam_id JOIN students ON students.id = student_id JOIN templates ON templates.id = exams.template_id '
    '${studentId == null ? '' : 'WHERE student_id = ?'} ORDER BY results.id DESC',
    [?studentId],
  );

  Future<void> save(
    Exam exam,
    Student student,
    String? token,
    List<int> answers, {
    bool retake = false,
    bool replace = false,
  }) async {
    await db.transaction((txn) async {
      final previous = await txn.query(
        'results',
        where: 'exam_id = ? AND student_id = ?',
        whereArgs: [exam.id, student.id],
        orderBy: 'attempt DESC',
        limit: 1,
      );
      if (previous.isNotEmpty && !retake && !replace) {
        throw const DuplicateResult();
      }
      if (token != null) {
        final used = await txn.query(
          'results',
          where: 'token = ? AND (student_id <> ? OR exam_id <> ?)',
          whereArgs: [token, student.id, exam.id],
        );
        final linked = await txn.query(
          'sheet_links',
          where: 'token = ? AND (student_id <> ? OR exam_id <> ?)',
          whereArgs: [token, student.id, exam.id],
        );
        if (used.isNotEmpty || linked.isNotEmpty) {
          throw const FormatException(
            'QR басқа оқушыға немесе тестке тіркелген.',
          );
        }
      }
      final values = {
        'exam_id': exam.id,
        'student_id': student.id,
        'token': token,
        'original_json': jsonEncode(answers),
        'answers_json': jsonEncode(answers),
        'pending': answers.any((a) => a < blank) ? 1 : 0,
        'scanned_at': DateTime.now().toIso8601String(),
      };
      if (replace && previous.isNotEmpty) {
        await txn.update(
          'results',
          values,
          where: 'id = ?',
          whereArgs: [previous.first['id']],
        );
      } else {
        final last = previous.isEmpty ? 0 : previous.first['attempt'] as int;
        await txn.insert('results', {...values, 'attempt': last + 1});
      }
      if (token != null) {
        await txn.insert('sheet_links', {
          'token': token,
          'student_id': student.id,
          'exam_id': exam.id,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    });
  }

  Future<void> review(int id, List<int> answers) async {
    await db.update(
      'results',
      {
        'answers_json': jsonEncode(answers),
        'pending': answers.any((a) => a < blank) ? 1 : 0,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }
}

class DuplicateResult implements Exception {
  const DuplicateResult();
}

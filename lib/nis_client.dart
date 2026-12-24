import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:camera/camera.dart';

class NisError implements Exception {
  const NisError(this.message, {this.expired = false, this.statusCode});

  final String message;
  final bool expired;
  final int? statusCode;
}

class ScanStatus {
  ScanStatus.fromJson(Map<String, Object?> data)
    : state = data['state'] as String? ?? 'unmatched',
      message = data['message'] as String? ?? '',
      correct = data['correct'] as int?,
      questions = data['questions'] as int?,
      score = data['score'] as String?,
      maximum = data['maximum'] as String?,
      review = data['review'] as String? ?? '',
      duplicate =
          data['duplicate'] as bool? ??
          (data['message'] == 'Бұрынғы нәтиже' ||
              ((data['message'] as String?)?.startsWith('Қайталанған ') ??
                  false)),
      resultId = data['result_id'] as int?,
      canRescan = data['can_rescan'] as bool? ?? false,
      _registered = data['registered'] as bool?,
      _needsReview = data['needs_review'] as bool?,
      progress = switch (data['progress']) {
        final Map<String, Object?> value => ScanProgress.fromJson(value),
        _ => null,
      },
      preliminary =
          data['preliminary'] as bool? ??
          ((data['review'] as String?)?.isNotEmpty ?? false);

  final String state, message, review;
  final int? correct, questions, resultId;
  final bool preliminary, duplicate, canRescan;
  final bool? _registered, _needsReview;
  final String? score, maximum;
  final ScanProgress? progress;
  bool get processing => state == 'processing';
  bool get registered => _registered ?? (state == 'scored' || state == 'saved');
  bool get needsReview => _needsReview ?? (preliminary || state == 'unmatched');
}

class ScanProgress {
  ScanProgress.fromJson(Map<String, Object?> data)
    : exam = data['exam'] as String,
      group = data['group'] as String,
      scope = data['scope'] as String? ?? "${data['exam']}:${data['group']}",
      currentSection = data['current_section'] as int,
      fetchedAt = data['fetched_at'] as String?,
      sections = (data['sections'] as List<Object?>)
          .cast<Map<String, Object?>>()
          .map(ScanSectionProgress.fromJson)
          .toList(growable: false);

  final String exam, group, scope;
  final int currentSection;
  final String? fetchedAt;
  final List<ScanSectionProgress> sections;
}

class ScanSectionProgress {
  ScanSectionProgress.fromJson(Map<String, Object?> data)
    : number = data['section'] as int,
      accepted = data['accepted'] as int,
      expected = data['expected'] as int,
      missing = data['missing'] as int,
      review = data['review'] as int? ?? 0,
      absent = data['absent'] as int?,
      updatedAt = data['updated_at'] as String?;

  final int number, accepted, expected, missing, review;
  final int? absent;
  final String? updatedAt;
}

class NisClient {
  static const host = 'nistest.bilim.trade';
  static const _origin = 'https://nistest.bilim.trade';
  static const _sessionPath = '/api/mobile/session/';
  static const _timeout = Duration(seconds: 25);

  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  final _cookies = <String, Cookie>{};
  String? _csrf, _operator;

  static String captureId() {
    final random = Random.secure();
    final bytes = List.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 15) | 64;
    bytes[8] = (bytes[8] & 63) | 128;
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return [
      hex.substring(0, 8),
      hex.substring(8, 12),
      hex.substring(12, 16),
      hex.substring(16, 20),
      hex.substring(20),
    ].join('-');
  }

  Future<void> signIn(String username, String password) async {
    _cookies.clear();
    _csrf = null;
    final initial = await _request('GET', _sessionPath);
    _csrf = initial['csrf'] as String?;
    if (_csrf == null) throw const NisError('Кіру сұрауы расталмады.');
    final form = Uri(
      queryParameters: {'username': username, 'password': password},
    ).query;
    final response = await _request(
      'POST',
      _sessionPath,
      write: (request) async {
        request.headers.contentType = ContentType(
          'application',
          'x-www-form-urlencoded',
          charset: 'utf-8',
        );
        request.add(utf8.encode(form));
      },
    );
    _csrf = response['csrf'] as String?;
    if (_csrf == null || !_cookies.containsKey('sessionid')) {
      throw const NisError('Сервер кіруді растамады.');
    }
    final operatorId = response['operator'] as String?;
    if (_operator != null && operatorId != _operator) {
      _cookies.clear();
      _csrf = null;
      throw const NisError(
        'Сканды жалғастыру үшін бұрынғы аккаунтпен кіріңіз.',
      );
    }
    _operator = operatorId;
  }

  Future<ScanStatus> submit(String id, XFile photo, {String? retryOf}) async {
    final size = await photo.length();
    if (size <= 0 || size > 25 * 1024 * 1024) {
      throw const NisError('Сурет 25 МБ-тан аспауы керек.', statusCode: 413);
    }
    final boundary = 'bilim-${captureId()}';
    final prefix = ascii.encode(
      '--$boundary\r\n'
      'Content-Disposition: form-data; name="photo"; filename="scan.jpg"\r\n'
      'Content-Type: image/jpeg\r\n\r\n',
    );
    final suffix = ascii.encode('\r\n--$boundary--\r\n');
    final response = await _request(
      'POST',
      '/api/mobile/scans/$id/',
      write: (request) async {
        request.headers.contentType = ContentType(
          'multipart',
          'form-data',
          parameters: {'boundary': boundary},
        );
        if (retryOf != null) request.headers.set('X-Bilim-Retry-Of', retryOf);
        request.contentLength = prefix.length + size + suffix.length;
        request.add(prefix);
        await request.addStream(photo.openRead());
        request.add(suffix);
      },
    );
    return ScanStatus.fromJson(response);
  }

  Future<ScanStatus> status(String id) async =>
      ScanStatus.fromJson(await _request('GET', '/api/mobile/scans/$id/'));

  Future<Map<String, Object?>> estimate(
    String id, {
    required String token,
    required String layout,
    required String answers,
  }) => _request(
    'POST',
    '/api/mobile/scans/$id/estimate/',
    write: (request) async {
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode({'token': token, 'layout': layout, 'answers': answers}),
        ),
      );
    },
  );

  Future<ScanProgress?> progress(String id) async {
    final data = await _request(
      'GET',
      '/api/mobile/scans/$id/',
      query: {'progress': '1'},
    );
    final value = data['progress'];
    return value is Map<String, Object?> ? ScanProgress.fromJson(value) : null;
  }

  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Future<void> Function(HttpClientRequest)? write,
  }) async {
    HttpClientRequest? request;
    try {
      final outgoing = await _http.openUrl(
        method,
        Uri.https(host, path, query),
      );
      request = outgoing;
      outgoing.followRedirects = false;
      outgoing.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (method == 'POST') {
        outgoing.headers.set('Origin', _origin);
        outgoing.headers.set('X-CSRFToken', _csrf ?? '');
      }
      outgoing.cookies.addAll(_cookies.values);
      if (write != null) await write(outgoing).timeout(_timeout);
      final response = await outgoing.close().timeout(_timeout);
      for (final cookie in response.cookies) {
        if (cookie.name != 'sessionid' && cookie.name != 'csrftoken') continue;
        if (cookie.maxAge == 0 || cookie.value.isEmpty) {
          _cookies.remove(cookie.name);
        } else {
          _cookies[cookie.name] = cookie;
        }
      }
      final json = response.headers.contentType?.mimeType == 'application/json';
      if (!json) {
        await response.drain<void>().timeout(_timeout);
        if (response.statusCode == 403 && path != _sessionPath) {
          throw const NisError('Жүйеге қайта кіріңіз.', expired: true);
        }
        throw const NisError('Серверден жауап алынбады.');
      }
      final body = await utf8.decoder.bind(response).join().timeout(_timeout);
      final data = jsonDecode(body) as Map<String, Object?>;
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final expired = response.statusCode == 401 && path != _sessionPath;
        final message = response.statusCode == 429
            ? 'Кіру уақытша шектелді. 15 минуттан кейін қайталаңыз.'
            : data['message'] as String? ?? 'Сервер сұрауды орындай алмады.';
        throw NisError(
          message,
          expired: expired,
          statusCode: response.statusCode,
        );
      }
      return data;
    } on TimeoutException {
      request?.abort();
      throw const NisError('Серверден жауап күту уақыты аяқталды.');
    } on IOException {
      request?.abort();
      throw const NisError(
        'Серверге қосылу мүмкін болмады. Интернетті тексеріңіз.',
      );
    } on FormatException {
      throw const NisError('Сервер жарамсыз жауап қайтарды.');
    }
  }

  void close() => _http.close(force: true);
}

import 'nis_client.dart';

class ScanIssue {
  const ScanIssue({
    required this.capture,
    required this.reason,
    this.retryOf,
    this.progress,
  });

  final String capture, reason;
  final String? retryOf;
  final ScanProgress? progress;
}

class ScanBatchTotals {
  final _entries = <Object, ScanStatus>{};
  final _classes = <String, ScanProgress>{};
  final _receipts = <String, String>{};
  final _issues = <String, ScanIssue>{};

  int get saved => _entries.values.where((item) => item.registered).length;
  int get review => _entries.values.where((item) => item.needsReview).length;
  List<ScanProgress> get classes => _classes.values.toList(growable: false);
  List<ScanIssue> get issues => _issues.values.toList(growable: false);
  Map<String, String> get receipts => Map.of(_receipts);

  bool updateProgress(String scope, String receipt, ScanProgress progress) {
    if (_receipts[scope] != receipt || progress.scope != scope) return false;
    _classes[scope] = progress;
    return true;
  }

  void add(
    ScanStatus result, {
    String? capture,
    String? receipt,
    String? retryOf,
  }) {
    if (result.processing) return;
    if (result.progress case final progress?) {
      _classes[progress.scope] = progress;
      if (receipt != null) _receipts[progress.scope] = receipt;
    }

    final key = capture ?? Object();
    if (capture != null) {
      final before = _issues[capture];
      if (result.needsReview ||
          result.canRescan ||
          (before != null && result.duplicate && result.progress == null)) {
        final eligibleReceipt = result.canRescan && !result.duplicate
            ? receipt
            : retryOf ?? before?.retryOf;
        _issues[capture] = ScanIssue(
          capture: capture,
          reason: result.review.isNotEmpty
              ? result.review
              : result.message.isNotEmpty
              ? result.message
              : 'Парақты тексеру қажет.',
          retryOf: eligibleReceipt,
          progress: result.progress ?? before?.progress,
        );
      } else {
        _issues.remove(capture);
      }
    }
    if (result.duplicate) {
      if (result.progress != null &&
          !result.canRescan &&
          _entries[key]?.registered == false) {
        _entries.remove(key);
      }
      return;
    }

    if (!result.registered && _entries[key]?.registered == true) return;
    final id = result.resultId;
    if (id != null) {
      final repeated = _entries.keys
          .where(
            (previous) => previous != key && _entries[previous]?.resultId == id,
          )
          .toList();
      for (final previous in repeated) {
        _entries.remove(previous);
        _issues.remove(previous);
      }
    }
    _entries[key] = result;
  }

  void clear() {
    _entries.clear();
    _classes.clear();
    _receipts.clear();
    _issues.clear();
  }
}

class PageTurn {
  static const _requiredMissingFrames = 4;
  static const _resultTime = Duration(seconds: 5);

  int _missingFrames = 0;
  Duration? _readyAt;

  bool get removed => _missingFrames >= _requiredMissingFrames;

  // Require consecutive absent-marker frames so a single missed detection
  // cannot advance the camera. Latch the removal even if a new sheet appears.
  bool observe({required bool pageMissing}) {
    if (removed) return false;
    _missingFrames = pageMissing ? _missingFrames + 1 : 0;
    return removed;
  }

  bool ready(Duration visibleTime, {required bool resultShown}) {
    if (!removed || !resultShown) return false;
    final deadline = _readyAt ??= visibleTime + _resultTime;
    return visibleTime >= deadline;
  }

  void breakSequence() {
    if (!removed) _missingFrames = 0;
  }

  void reset() {
    _missingFrames = 0;
    _readyAt = null;
  }
}

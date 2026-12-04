import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// State of the current or most recent Drive transfer.
class MokuroDownloadStatus {
  /// An active transfer or its terminal result.
  const MokuroDownloadStatus({
    required this.title,
    required this.detail,
    this.fraction,
    this.active = true,
    this.ready = false,
    this.canBackground = true,
  });

  /// Display name of the selected volume or archive.
  final String title;

  /// Current transfer phase, byte count, or error.
  final String detail;

  /// Fraction of downloaded bytes, null while the total is unknown.
  final double? fraction;

  /// Whether a task owns this download slot.
  final bool active;

  /// Whether the volume is available to open.
  final bool ready;

  /// Whether the system granted background execution for this download.
  final bool canBackground;
}

/// Owns one download independently of the picker and its routes.
class MokuroBackgroundDownload extends ValueNotifier<MokuroDownloadStatus?> {
  /// Creates the process-wide channel handler for Mokuro downloads.
  MokuroBackgroundDownload() : super(null) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'expired') {
        final task = _task;
        if (task != null && task.id == call.arguments) {
          task._expire();
        }
      }
    });
  }

  static const _channel = MethodChannel(
    'app.arianneorpilla.yuuna/mokuro_download_background',
  );
  MokuroDownloadWork? _task;
  int _nextId = 0;

  /// Starts the job without awaiting the transfer. Returns false when busy.
  bool start(String title, Future<void> Function(MokuroDownloadWork) run) {
    if (_task != null) {
      return false;
    }
    final task = MokuroDownloadWork._(++_nextId, (detail, fraction, background) {
      value = MokuroDownloadStatus(
        title: title,
        detail: detail,
        fraction: fraction,
        canBackground: background,
      );
    });
    _task = task;
    value = MokuroDownloadStatus(title: title, detail: 'Preparing download…');
    unawaited(_run(task, title, run));
    return true;
  }

  Future<void> _run(MokuroDownloadWork task, String title,
      Future<void> Function(MokuroDownloadWork) run) async {
    var success = false;
    String? failure;
    try {
      task._canBackground =
          await _invoke<bool>('start', {'id': task.id, 'title': title}) ?? false;
      task.text('Preparing download…');
      task.checkActive();
      await run(task);
      success = true;
    } on FormatException catch (error) {
      failure = error.message;
    } catch (_) {
      failure = 'Could not download this volume. Check storage and your connection.';
    } finally {
      task._cancel = null;
      await _invoke<void>('finish', {'id': task.id, 'success': success});
      _task = null;
      value = MokuroDownloadStatus(
        title: title,
        detail: success
            ? 'Ready to read offline'
            : task._expired
                ? 'The system stopped the background download. Try again.'
                : failure!,
        active: false,
        ready: success,
      );
    }
  }

  static Future<T?> _invoke<T>(
      String method, Map<String, Object?> arguments) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      // Foreground-only on platforms without the native channel.
    } on PlatformException {
      // A denied background assertion does not prevent a foreground download.
    }
    return null;
  }
}

/// The active job's progress and system-expiration hooks.
class MokuroDownloadWork {
  MokuroDownloadWork._(this.id, this._update);

  /// Generation identifier shared with the native task.
  final int id;
  final void Function(String, double?, bool) _update;
  final _time = Stopwatch()..start();
  Duration? _lastUpdate;
  int? _lastTotal;
  bool _canBackground = true;
  bool _expired = false;
  void Function()? _cancel;

  /// Reports bytes received; platform and Flutter updates are throttled.
  void bytes(int received, int? total) {
    if (_expired) {
      return;
    }
    final now = _time.elapsed;
    final known = total != null && total > 0;
    final last = _lastUpdate;
    if (last != null && total == _lastTotal && received != total &&
        now - last < const Duration(milliseconds: 250)) {
      return;
    }
    _lastUpdate = now;
    _lastTotal = total;
    text(
      known
          ? '${_size(received)} of ${_size(total)}'
          : received > 0
              ? '${_size(received)} downloaded'
              : 'Preparing download…',
      fraction: known ? (received / total).clamp(0.0, 1.0).toDouble() : null,
    );
  }

  /// Reports a local finishing phase without inventing a byte percentage.
  void text(String detail, {double? fraction}) {
    if (!_expired) {
      _update(detail, fraction, _canBackground);
      if (_canBackground) {
        unawaited(MokuroBackgroundDownload._invoke<void>('progress', {
          'id': id,
          'detail': detail,
          'fraction': fraction,
        }));
      }
    }
  }

  /// Registers the transport cancellation action for this job.
  void registerCancel(void Function() cancel) {
    if (_expired) {
      cancel();
    } else {
      _cancel = cancel;
    }
  }

  /// Throws if the system ended the time allotted to this transfer.
  void checkActive() {
    if (_expired) {
      throw const FormatException('The system stopped the background download.');
    }
  }

  /// Cancels once; the operation still owns cleanup of its staged files.
  void _expire() {
    if (_expired) {
      return;
    }
    _expired = true;
    _cancel?.call();
    _cancel = null;
  }

  static String _size(int bytes) => bytes < 1024 * 1024
      ? '${(bytes / 1024).toStringAsFixed(0)} KiB'
      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
}

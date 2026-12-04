import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:yuuna/src/utils/misc/mokuro_drive_progress_api.dart';

/// Independent of the archive filename, sandbox path, and Drive link spelling.
Future<String> mokuroVolumeFingerprint(File html) async =>
    (await sha256.bind(html.openRead()).first).toString();

/// Private per-account bookmark cache and durable outbox. Network work never
/// holds the local write queue or delays saving a page to disk.
class MokuroProgressSync {
  /// Uses the source's persistent preferences and current account credentials.
  MokuroProgressSync({
    required String? Function(String key) read,
    required Future<void> Function(String key, String value) write,
    required Future<String?> Function(String account) tokenFor,
    MokuroDriveProgressApi? api,
    DateTime Function()? now,
  })  : _read = read,
        _write = write,
        _tokenFor = tokenFor,
        _api = api ?? MokuroDriveProgressApi(),
        _now = now ?? DateTime.now;

  final String? Function(String) _read;
  final Future<void> Function(String, String) _write;
  final Future<String?> Function(String) _tokenFor;
  final MokuroDriveProgressApi _api;
  final DateTime Function() _now;
  Future<void> _local = Future<void>.value();
  Future<void> _network = Future<void>.value();

  /// Last known bookmark for the selected account and volume.
  MokuroReadingProgress? local(String account, String volume) =>
      _decode(_read(_key(account, volume)))?.progress;

  /// Whether an offline bookmark still needs to be sent to Drive.
  bool hasPending(String account) => _pending(account).isNotEmpty;

  /// Saves a page change to disk before cloud synchronization.
  Future<void> record(String account, String volume, int page) =>
      _change(() => _record(account, volume, page));

  Future<MokuroReadingProgress> _record(
      String account, String volume, int page) async {
    final key = _key(account, volume);
    final previous = _decode(_read(key))?.progress;
    if (previous?.page == page) {
      return previous!;
    }
    final writer = await _writer();
    var now = _now().toUtc();
    if (previous != null && !now.isAfter(previous.updatedAt)) {
      now = previous.updatedAt.add(const Duration(microseconds: 1));
    }
    final pendingKey = _pendingKey(account);
    final pending = _pending(account);
    // A kill between writes can leave a stale index, not a lost upload.
    if (pending.add(volume)) {
      await _write(pendingKey, pending.join(','));
    }
    final progress = MokuroReadingProgress(page: page, updatedAt: now, writer: writer);
    await _write(key, _encode(progress, pending: true));
    return progress;
  }

  /// Resolves a single volume; a late response cannot overwrite a newer page.
  Future<MokuroReadingProgress?> refresh(String account, String volume,
          {int? initialPage}) =>
      _request(() async {
        final token = await _tokenFor(account);
        if (token == null) {
          return local(account, volume);
        }
        return _exchange(account, volume, token, initialPage: initialPage);
      });

  /// Uploads this account's queued bookmarks, leaving them on disk on failure.
  Future<void> flush(String account) => _request(() async {
        if (_pending(account).isEmpty) {
          return;
        }
        final token = await _tokenFor(account);
        if (token == null) {
          return;
        }
        for (final volume in _pending(account)) {
          await _exchange(account, volume, token);
        }
      });

  Future<MokuroReadingProgress?> _exchange(
      String account, String volume, String token, {int? initialPage}) async {
    final key = _key(account, volume);
    final remote = await _api.latest(token: token, volume: volume);
    final upload = await _change(() async {
      final current = _decode(_read(key));
      if (remote != null &&
          (current == null || _compare(remote, current.progress) >= 0)) {
        if (current == null || current.pending ||
            _compare(remote, current.progress) != 0 ||
            remote.page != current.progress.page) {
          await _write(key, _encode(remote, pending: false));
        }
        await _dequeue(account, volume);
        return null;
      }
      if (current == null && remote == null && initialPage != null) {
        return _record(account, volume, initialPage);
      }
      if (current == null || !current.pending) {
        await _dequeue(account, volume);
        return null;
      }
      return current.progress;
    });
    if (upload != null) {
      await _api.save(token: token, volume: volume, writer: upload.writer!,
          progress: upload);
      await _change(() async {
        final current = _decode(_read(key));
        if (current != null && _compare(current.progress, upload) == 0) {
          await _write(key, _encode(upload, pending: false));
          await _dequeue(account, volume);
        }
      });
    }
    return local(account, volume);
  }

  Future<String> _writer() async {
    const key = 'drive_progress_writer';
    final stored = _read(key);
    if (stored != null) {
      return stored;
    }
    final random = Random.secure();
    final writer = List.generate(16, (_) => random.nextInt(256)
        .toRadixString(16).padLeft(2, '0')).join();
    await _write(key, writer);
    return writer;
  }

  String _key(String account, String volume) => '${_pendingKey(account)}:$volume';
  String _pendingKey(String account) => 'drive_progress:$account';

  Set<String> _pending(String account) {
    final index = _read(_pendingKey(account));
    return index == null || index.isEmpty ? {} : index.split(',').toSet();
  }

  Future<void> _dequeue(String account, String volume) async {
    final pending = _pending(account);
    if (pending.remove(volume)) {
      await _write(_pendingKey(account), pending.join(','));
    }
  }

  Future<T> _change<T>(Future<T> Function() operation) {
    final result = _local.then((_) => operation());
    _local = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<T> _request<T>(Future<T> Function() operation) {
    final result = _network.then((_) => operation());
    _network = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  static int _compare(MokuroReadingProgress a, MokuroReadingProgress b) {
    final instant = a.updatedAt.compareTo(b.updatedAt);
    return instant != 0 ? instant : (a.writer ?? '').compareTo(b.writer ?? '');
  }

  static String _encode(MokuroReadingProgress progress, {required bool pending}) =>
      '${progress.page}:${progress.updatedAt.microsecondsSinceEpoch}:${progress.writer ?? ''}:${pending ? 1 : 0}';

  static ({MokuroReadingProgress progress, bool pending})? _decode(String? data) {
    final parts = data?.split(':');
    if (parts == null || parts.length != 4) {
      return null;
    }
    final page = int.tryParse(parts[0]);
    final micros = int.tryParse(parts[1]);
    if (page == null || page < 0 || micros == null) {
      return null;
    }
    return (
      progress: MokuroReadingProgress(
        page: page,
        updatedAt: DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true),
        writer: parts[2],
      ),
      pending: parts[3] == '1',
    );
  }
}

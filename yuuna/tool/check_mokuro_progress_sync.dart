import 'dart:async';
import 'dart:io';

import 'package:yuuna/src/utils/misc/mokuro_drive_progress_api.dart';
import 'package:yuuna/src/utils/misc/mokuro_progress_sync.dart';

const _a = 'account-a';
const _b = 'account-b';
final _first = '1'.padLeft(64, '0');
final _second = '2'.padLeft(64, '0');

Future<void> main() async {
  final directory = await Directory.systemTemp.createTemp('mokuro-identity-');
  try {
    final original = await File('${directory.path}/volume.html').writeAsString('pages 1–8');
    final copy = await original.copy('${directory.path}/renamed.html');
    final key = await mokuroVolumeFingerprint(original);
    _expect(await mokuroVolumeFingerprint(copy) == key, 'rename changed identity');
    await copy.writeAsString('different pages');
    _expect(await mokuroVolumeFingerprint(copy) != key, 'different volumes collide');
  } finally {
    await directory.delete(recursive: true);
  }

  final cloud = _Cloud();
  final firstDevice = _Device(cloud);
  final secondDevice = _Device(cloud);
  firstDevice.online = false;
  await firstDevice.sync.record(_a, _first, 12);
  await firstDevice.sync.record(_a, _second, 29);
  await firstDevice.sync.flush(_a);
  _expect(cloud.writes == 0, 'offline progress must remain local');
  firstDevice.restart();
  _expect(firstDevice.sync.local(_a, _first)?.page == 12, 'offline restart lost page');
  _expect(firstDevice.sync.local(_b, _first) == null, 'bookmark leaked across accounts');
  firstDevice.online = true;
  await firstDevice.sync.flush(_b);
  _expect(cloud.writes == 0, 'account switch uploaded another account’s outbox');
  await firstDevice.sync.flush(_a);
  _expect(!firstDevice.sync.hasPending(_a), 'synced uploads remain pending');
  _expect((await secondDevice.sync.refresh(_a, _first))?.page == 12, 'second device skipped first upload');
  _expect((await secondDevice.sync.refresh(_a, _second))?.page == 29, 'second volume was not uploaded');

  secondDevice.now = secondDevice.now.add(const Duration(minutes: 1));
  await secondDevice.sync.record(_a, _first, 2);
  await secondDevice.sync.flush(_a);
  _expect((await firstDevice.sync.refresh(_a, _first))?.page == 2, 'the newest bookmark must win even when rereading');

  firstDevice.now = firstDevice.now.add(const Duration(minutes: 3));
  final entered = Completer<void>();
  final response = Completer<void>();
  cloud.pause = () async {
    entered.complete();
    await response.future;
  };
  final pull = firstDevice.sync.refresh(_a, _first);
  await entered.future;
  await firstDevice.sync.record(_a, _first, 7);
  response.complete();
  _expect((await pull)?.page == 7, 'a stale pull replaced a page turned during the request');
  _expect((await secondDevice.sync.refresh(_a, _first))?.page == 7, 'the new page did not transfer');

  final newVolume = '3'.padLeft(64, '0');
  await firstDevice.sync.refresh(_a, newVolume, initialPage: 21);
  _expect((await secondDevice.sync.refresh(_a, newVolume, initialPage: 18))?.page == 21,
      'existing cloud bookmark must take precedence over an untracked local position');
  final writes = cloud.writes;
  await secondDevice.sync.record(_a, newVolume, 21);
  await secondDevice.sync.flush(_a);
  _expect(cloud.writes == writes, 'an unchanged page created another upload');
  stdout.writeln('Mokuro progress sync checks passed.');
}

void _expect(bool condition, String reason) {
  if (!condition) {
    throw StateError(reason);
  }
}

class _Device {
  _Device(this.api) {
    restart();
  }

  final _Cloud api;
  final storage = <String, String>{};
  late MokuroProgressSync sync;
  var online = true;
  var now = DateTime.utc(2026, 4, 5);

  void restart() {
    sync = MokuroProgressSync(
      read: (key) => storage[key],
      write: (key, value) async { storage[key] = value; },
      tokenFor: (account) async => online ? account : null,
      now: () => now,
      api: api,
    );
  }
}

class _Cloud extends MokuroDriveProgressApi {
  final records = <(String, String, String), MokuroReadingProgress>{};
  Future<void> Function()? pause;
  int writes = 0;

  @override
  Future<MokuroReadingProgress?> latest({required String token, required String volume}) async {
    final match = records.entries.where((row) => row.key.$1 == token && row.key.$2 == volume)
        .map((row) => row.value).toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    final wait = pause;
    pause = null;
    await wait?.call();
    return match.firstOrNull;
  }

  @override
  Future<void> save({required String token, required String volume, required String writer,
      required MokuroReadingProgress progress}) async {
    writes++;
    records[(token, volume, writer)] = MokuroReadingProgress(
      page: progress.page,
      updatedAt: progress.updatedAt,
      writer: writer,
    );
  }
}

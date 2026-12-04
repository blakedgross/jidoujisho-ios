import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:yuuna/src/utils/misc/mokuro_volume_archive.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
);

/// Run with `dart run tool/check_mokuro_volume_archive.dart`.
Future<void> main() async {
  final sandbox = Directory.systemTemp.createTempSync('mokuro-archive-check-');
  try {
    final destination = Directory(p.join(sandbox.path, 'imports'))..createSync();
    final source = File(p.join(sandbox.path, 'fixture.zip'));
    final escaped = File(p.join(destination.path, 'escape.txt'));
    final legitimate = _zip([
      ArchiveFile.directory('Volumes/巻 一/'),
      ArchiveFile.string(
        'Volumes/巻 一/volume.html',
        _volume('pages/cover%20%231.png', 'pages/002.png'),
      ),
      ArchiveFile.noCompress('Volumes/巻 一/pages/cover #1.png', _png.length, _png),
      ArchiveFile.bytes('Volumes/巻 一/pages/002.png', _png),
      ArchiveFile.string('Volumes/巻 二/volume.html', _volume('cover.png')),
      ArchiveFile.bytes('Volumes/巻 二/cover.png', _png),
      ArchiveFile.string('README.html', '<p>Not a volume</p>'),
    ]);
    source.writeAsBytesSync(legitimate);
    final first = await importMokuroArchive(source, destination);
    final second = await importMokuroArchive(source, destination);
    _check(p.basename(first.path).startsWith('ZIP-'), 'Missing ZIP- prefix');
    _check(p.dirname(first.path) == destination.path, 'Wrong destination');
    _check(first.path != second.path, 'Repeated import reused the volume');
    final expected = [first.path, second.path]..sort();
    for (final volume in [first, second]) {
      for (final entry in [
        'Volumes/巻 一/volume.html',
        'Volumes/巻 一/pages/cover #1.png',
        'Volumes/巻 一/pages/002.png',
        'Volumes/巻 二/volume.html',
        'Volumes/巻 二/cover.png',
      ]) {
        _check(File(p.join(volume.path, entry)).existsSync(), 'Missing $entry');
      }
      _check(!File(p.join(volume.path, 'README.html')).existsSync(), 'Kept README');
    }

    Future<void> reject(String label, String message, [List<int>? bytes]) async {
      if (bytes != null) {
        source.writeAsBytesSync(bytes);
      }
      try {
        await importMokuroArchive(source, destination);
        throw StateError('$label: accepted an invalid ZIP');
      } on FormatException catch (error) {
        _check(error.message.contains(message), '$label: ${error.message}');
      }
      final actual = destination.listSync().map((entry) => entry.path).toList()
        ..sort();
      _check(actual.length == expected.length, '$label: left staging files');
      for (var i = 0; i < expected.length; i++) {
        _check(actual[i] == expected[i], '$label: changed another import');
      }
    }

    await reject('traversal', 'unsafe path', _zip([
      ArchiveFile.string('book.html', _volume('cover.png')),
      ArchiveFile.string('../escape.txt', 'outside staging'),
      ArchiveFile.bytes('cover.png', _png),
    ]));
    _check(!escaped.existsSync(), 'Traversed out of staging');
    await reject('link', 'link or special file', _zip([
      ArchiveFile.string('book.html', _volume('cover.png')),
      ArchiveFile.bytes('cover.png', _png),
      ArchiveFile.symlink('outside', '../'),
    ]));
    await reject('collision', 'conflicting paths', _zip([
      ArchiveFile.string('book.html', _volume('Pages/cover.png')),
      ArchiveFile.bytes('Pages/cover.png', _png),
      ArchiveFile.bytes('pages/other.png', _png),
    ]));
    await reject('no volume', 'must contain Mokuro HTML', _zip([
      ArchiveFile.string(
        'not-mokuro.html',
        '<!-- <div class="pageContainer" id="popupAbout"></div> -->',
      ),
      ArchiveFile.bytes('cover.png', _png),
    ]));
    await reject('fake image', 'must contain Mokuro HTML', _zip([
      ArchiveFile.string('book.html', _volume('cover.png')),
      ArchiveFile.string('cover.png', 'This is not an image, even with .png'),
      ArchiveFile.bytes('unreferenced.png', _png),
    ]));
    await reject('missing second page', 'must contain Mokuro HTML', _zip([
      ArchiveFile.string('book.html', _volume('cover.png', 'missing.png')),
      ArchiveFile.bytes('cover.png', _png),
    ]));
    await reject('external cover', 'must contain Mokuro HTML', _zip([
      ArchiveFile.string('book.html', _volume('https://example.com/cover.png')),
      ArchiveFile.bytes('cover.png', _png),
    ]));

    final expandedLimit = Uint8List.fromList(legitimate);
    final expandedHeader = ByteData.sublistView(expandedLimit);
    final central = expandedHeader.getUint32(expandedLimit.length - 6, Endian.little);
    expandedHeader.setUint32(central + 24, (2 << 30) + 1, Endian.little);
    await reject('expanded size', 'exceeds 2 GiB', expandedLimit);

    final countLimit = Uint8List.fromList(legitimate);
    final countHeader = ByteData.sublistView(countLimit);
    countHeader.setUint16(countLimit.length - 14, 20001, Endian.little);
    countHeader.setUint16(countLimit.length - 12, 20001, Endian.little);
    await reject('entry count', 'too many entries', countLimit);

    // A sparse file exercises the compressed size limit without allocating it.
    final sparse = source.openSync(mode: FileMode.write);
    try {
      sparse.truncateSync((1 << 30) + 1);
    } finally {
      sparse.closeSync();
    }
    await reject('compressed size', 'exceeds 1 GiB');
    stdout.writeln('Mokuro archive checks passed.');
  } finally {
    sandbox.deleteSync(recursive: true);
  }
}

String _volume(String cover, [String? secondPage]) {
  String page(String asset) =>
      '''<div class="pageContainer" style="background-image: url('$asset');"></div>''';
  return '<!doctype html><div id="popupAbout"></div>'
      '${page(cover)}${secondPage == null ? '' : page(secondPage)}';
}

List<int> _zip(List<ArchiveFile> entries) {
  final archive = Archive();
  for (final entry in entries) {
    archive.add(entry);
  }
  return ZipEncoder().encode(archive);
}

void _check(bool condition, String message) {
  if (!condition) {
    throw StateError(message);
  }
}

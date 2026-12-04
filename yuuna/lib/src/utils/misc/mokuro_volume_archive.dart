import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;
import 'package:path/path.dart' as p;

const _maxCompressedBytes = 1024 * 1024 * 1024;
const _maxExpandedBytes = 2 * 1024 * 1024 * 1024;
const _maxHtmlBytes = 16 * 1024 * 1024;
const _maxEntries = 20000;
const _stagingPrefix = '.zip-import-';
final _unsafeName = RegExp(r'[\\:\x00-\x1f\x7f]');
final _windowsDevice = RegExp(
  r'^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)',
  caseSensitive: false,
);
final _background = RegExp(
  r'''(?:^|;)\s*background-image\s*:\s*url\(\s*(?:"([^"]+)"|'([^']+)'|([^\s)]+))\s*\)''',
  caseSensitive: false,
);

typedef _ArchivePath = ({String name, bool directory, bool explicit});

/// Imports a traditional Mokuro HTML ZIP into an existing [destinationRoot].
/// Relative paths are preserved, including when a ZIP contains several volumes.
Future<Directory> importMokuroArchive(File archive, Directory destinationRoot) {
  final archivePath = archive.absolute.path;
  final rootPath = p.normalize(destinationRoot.absolute.path);
  return Isolate.run(() => _importArchive(archivePath, rootPath));
}

Directory _importArchive(String archivePath, String rootPath) {
  if (FileSystemEntity.typeSync(archivePath, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const FormatException('The Mokuro ZIP is not a regular file.');
  }
  if (FileSystemEntity.typeSync(rootPath, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw FileSystemException('Missing Mokuro destination directory', rootPath);
  }

  final input = InputFileStream(archivePath);
  try {
    if (input.totalLength > _maxCompressedBytes) {
      throw const FormatException('The Mokuro ZIP exceeds 1 GiB.');
    }
    final staging = Directory(rootPath).createTempSync(_stagingPrefix);
    try {
      _extractArchive(input, staging.path);
      final suffix = p.basename(staging.path).substring(_stagingPrefix.length);
      final target = p.join(rootPath, 'ZIP-$suffix');
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw FileSystemException('Mokuro destination already exists', target);
      }
      return staging.renameSync(target);
    } finally {
      if (staging.existsSync()) {
        staging.deleteSync(recursive: true);
      }
    }
  } on ArchiveException {
    throw const FormatException('The Mokuro ZIP is corrupt or unsupported.');
  } finally {
    input.closeSync();
  }
}

void _extractArchive(InputFileStream input, String root) {
  final zip = ZipDirectory();
  final paths = <String, _ArchivePath>{};
  final htmlPaths = <({String path, int size})>[];
  var count = 0;
  var expanded = 0;
  // The high-level ZipDecoder reads symlink payloads and deduplicates names.
  // Check each raw header before opening its payload instead.
  for (final header in zip.headers(input, verify: true)) {
    if (++count > _maxEntries || zip.totalCentralDirectoryEntries > _maxEntries) {
      throw const FormatException('The Mokuro ZIP has too many entries.');
    }
    if (zip.numberOfThisDisk != 0 ||
        zip.diskWithTheStartOfTheCentralDirectory != 0 ||
        zip.totalCentralDirectoryEntriesOnThisDisk !=
            zip.totalCentralDirectoryEntries ||
        zip.totalCentralDirectoryEntries < 1 ||
        header.diskNumberStart != 0 ||
        header.localHeaderOffset < 0 ||
        header.localHeaderOffset >= zip.centralDirectoryOffset ||
        header.generalPurposeBitFlag & 0x2041 != 0 ||
        (header.compressionMethod != 0 && header.compressionMethod != 8)) {
      throw const FormatException('The Mokuro ZIP uses unsupported features.');
    }
    final size = header.uncompressedSize;
    if (size < 0 || size > _maxExpandedBytes - expanded) {
      throw const FormatException('The expanded Mokuro ZIP exceeds 2 GiB.');
    }
    expanded += size;

    final attrs = header.externalFileAttributes;
    final type = (attrs >> 16) & 0xf000;
    if ((type != 0 && type != 0x8000 && type != 0x4000) || attrs & 0x400 != 0) {
      throw const FormatException(
        'The Mokuro ZIP contains a link or special file.',
      );
    }
    final isDirectory = header.filename.endsWith('/') ||
        type == 0x4000 ||
        attrs & 0x10 != 0;
    final outputPath = _makePath(root, header.filename, paths, isDirectory: isDirectory);
    if (isDirectory) {
      if (size != 0) {
        throw const FormatException(
          'The Mokuro ZIP contains an invalid directory.',
        );
      }
      continue;
    }

    final entry = header.file!;
    if (entry.flags != header.generalPurposeBitFlag ||
        entry.compressionMethod !=
            (header.compressionMethod == 0
                ? CompressionType.none
                : CompressionType.deflate) ||
        entry.compressedSize != header.compressedSize ||
        entry.uncompressedSize != size) {
      throw const FormatException(
        'The Mokuro ZIP has inconsistent file headers.',
      );
    }
    entry
      ..verify = true
      ..throwOnError = true;
    final output = OutputFileStream(outputPath, bufferSize: 64 * 1024);
    try {
      // Strict decompression checks the CRC and enforces the declared entry
      // size while writing. Writing directly to disk avoids buffering images.
      entry.decompress(output);
    } finally {
      output.closeSync();
    }
    final extension = p.extension(outputPath).toLowerCase();
    if (extension == '.html' || extension == '.htm') {
      htmlPaths.add((path: outputPath, size: size));
    }
  }

  if (count != zip.totalCentralDirectoryEntries) {
    throw const FormatException('The Mokuro ZIP has inconsistent entry counts.');
  }
  var foundVolume = false;
  for (final candidate in htmlPaths) {
    final file = File(candidate.path);
    if (p.extension(candidate.path).toLowerCase() == '.html' &&
        candidate.size <= _maxHtmlBytes && _isMokuroHtml(file, root)) {
      foundVolume = true;
    } else {
      // Only expose HTML the reader can open, not README files or metadata.
      file.deleteSync();
    }
  }
  if (!foundVolume) {
    throw const FormatException(
      'The ZIP must contain Mokuro HTML and its page images.',
    );
  }
}

String _makePath(
  String root,
  String name,
  Map<String, _ArchivePath> paths, {
  required bool isDirectory,
}) {
  final normalized = name.endsWith('/') ? name.substring(0, name.length - 1) : name;
  final parts = normalized.split('/');
  if (normalized.length > 1024 ||
      parts.length > 32 ||
      _unsafeName.hasMatch(normalized) ||
      parts.any((part) =>
          part.isEmpty ||
          part.endsWith('.') ||
          part.endsWith(' ') ||
          (Platform.isWindows && _windowsDevice.hasMatch(part)))) {
    throw const FormatException('The Mokuro ZIP contains an unsafe path.');
  }

  var output = root;
  for (var i = 0; i < parts.length; i++) {
    output = p.join(output, parts[i]);
    final last = i == parts.length - 1;
    final directory = !last || isDirectory;
    final key = output.toLowerCase();
    final old = paths[key];
    if (old != null) {
      if (old.name != output ||
          old.directory != directory ||
          (last && old.explicit)) {
        throw const FormatException(
          'The Mokuro ZIP contains conflicting paths.',
        );
      }
      if (!last) {
        continue;
      }
    } else {
      if (paths.length == _maxEntries) {
        throw const FormatException('The Mokuro ZIP has too many paths.');
      }
      // Also catch aliases imposed by the filesystem, e.g. Unicode
      // normalization differences on iOS, instead of overwriting an entry.
      if (FileSystemEntity.typeSync(output, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const FormatException(
          'The Mokuro ZIP contains conflicting paths.',
        );
      }
      if (directory) {
        Directory(output).createSync();
      }
    }
    paths[key] = (name: output, directory: directory, explicit: last);
  }
  return output;
}

bool _isMokuroHtml(File file, String root) {
  final references = mokuroPageImageReferences(html.parse(file.readAsBytesSync()));
  if (references == null) {
    return false;
  }

  final folder = p.dirname(file.path);
  for (final reference in references) {
    final url = Uri.tryParse(reference);
    if (url == null ||
        url.hasScheme ||
        url.hasAuthority ||
        url.hasAbsolutePath ||
        url.hasQuery ||
        url.hasFragment ||
        url.pathSegments.isEmpty ||
        url.pathSegments.any(
          (part) => part.contains('/') || _unsafeName.hasMatch(part),
        )) {
      return false;
    }
    final imagePath = p.normalize(p.join(folder, p.joinAll(url.pathSegments)));
    if (!p.isWithin(root, imagePath) || !isMokuroPageImage(imagePath)) {
      return false;
    }
  }
  return true;
}

/// Returns the inline page backgrounds used by traditional Mokuro HTML.
List<String>? mokuroPageImageReferences(Document document) {
  final pages = document.body?.querySelectorAll('.pageContainer');
  if (pages == null ||
      pages.isEmpty ||
      document.getElementById('popupAbout') == null ||
      document.querySelector('base[href]') != null) {
    return null;
  }
  final references = <String>[];
  for (final page in pages) {
    final match = _background.firstMatch(page.attributes['style'] ?? '');
    if (match == null) {
      return null;
    }
    references.add(match[1] ?? match[2] ?? match[3]!);
  }
  return references;
}

/// Checks the format and signature of an extracted Mokuro page image.
bool isMokuroPageImage(String path) {
  final extension = p.extension(path).toLowerCase();
  if (extension != '.jpg' &&
      extension != '.jpeg' &&
      extension != '.png' &&
      extension != '.webp' &&
      extension != '.avif') {
    return false;
  }
  if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) {
    return false;
  }
  final image = File(path).openSync();
  try {
    final bytes = image.readSync(16);
    if (bytes.length < 16) {
      return false;
    }
    return switch (extension) {
      '.jpg' || '.jpeg' => bytes[0] == 0xff && bytes[1] == 0xd8 && bytes[2] == 0xff,
      '.png' => _headerMatches(bytes, 0, const [137, 80, 78, 71, 13, 10, 26, 10]) &&
          _headerMatches(bytes, 12, 'IHDR'.codeUnits),
      '.webp' => _headerMatches(bytes, 0, 'RIFF'.codeUnits) &&
          _headerMatches(bytes, 8, 'WEBP'.codeUnits),
      '.avif' => _headerMatches(bytes, 4, 'ftyp'.codeUnits) &&
          (_headerMatches(bytes, 8, 'avif'.codeUnits) ||
              _headerMatches(bytes, 8, 'avis'.codeUnits)),
      _ => false,
    };
  } finally {
    image.closeSync();
  }
}

bool _headerMatches(List<int> bytes, int offset, List<int> signature) {
  for (var i = 0; i < signature.length; i++) {
    if (bytes[offset + i] != signature[i]) {
      return false;
    }
  }
  return true;
}

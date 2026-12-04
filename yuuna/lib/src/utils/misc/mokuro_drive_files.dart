import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import 'mokuro_volume_archive.dart';

const _host = 'www.googleapis.com';
const _files = '/drive/v3/files';
const _folderMime = 'application/vnd.google-apps.folder';
const _googleMimePrefix = 'application/vnd.google-apps.';
const _itemFields = 'id,name,mimeType,trashed,starred';
const _downloadFields = '$_itemFields,parents,size,md5Checksum';
const _maxHtmlBytes = 16 * 1024 * 1024;
const _maxJsonBytes = 8 * 1024 * 1024;
const _maxVolumeBytes = 2 * 1024 * 1024 * 1024;
const _maxPaths = 20000;
const _maxFolderPages = 1000;
const _maxCopies = 32;
const _assetWorkers = 4;
const _idleTimeout = Duration(seconds: 30);
const _importTimeout = Duration(minutes: 20);
final _driveId = RegExp(r'^[A-Za-z0-9_-]{1,256}$');
final _md5 = RegExp(r'^[a-f0-9]{32}$');
final _scheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');
final _windowsUnsafe = RegExp(r'[<>?"|*]');
final _unsafeName = RegExp(r'[/\\:\x00-\x1f\x7f]');
final _windowsDevice = RegExp(
  r'^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)',
  caseSensitive: false,
);

class MokuroDriveFile {
  const MokuroDriveFile({
    required this.id,
    required this.name,
    required this.isFolder,
    this.starred = false,
  });

  final String id;
  final String name;
  final bool isFolder;
  final bool starred;
}

class MokuroDriveFolderPage {
  const MokuroDriveFolderPage({required this.entries, this.nextPageToken});

  final List<MokuroDriveFile> entries;
  final String? nextPageToken;
}

/// Browses My Drive and downloads a standalone Mokuro HTML and its local assets.
class MokuroDriveFiles {
  MokuroDriveFiles({
    required Future<String?> Function() tokenFor,
    http.Client? client,
  })  : _tokenFor = tokenFor,
        _client = client ?? http.Client();

  final Future<String?> Function() _tokenFor;
  final http.Client _client;

  Future<MokuroDriveFolderPage> list({
    required String folderId,
    String? pageToken,
  }) =>
      _withDrive((drive) async {
        final page = await drive.folder(folderId, pageToken: pageToken);
        return MokuroDriveFolderPage(
          entries: [
            for (final item in page.items)
              if (!item.trashed && (item.isFolder || item.isHtml)) item.entry,
          ],
          nextPageToken: page.next,
        );
      });

  Future<MokuroDriveFolderPage> listStarred({String? pageToken}) =>
      _withDrive((drive) async {
        final page = await drive.list(
          "starred = true and trashed = false and mimeType = '$_folderMime'",
          pageToken: pageToken,
        );
        return MokuroDriveFolderPage(
          entries: [
            for (final item in page.items)
              if (item.starred && !item.trashed && item.isFolder) item.entry,
          ],
          nextPageToken: page.next,
        );
      });

  /// Returns null for a missing, trashed, or non-folder ID. Authorization and
  /// connection failures propagate so a transient error does not erase a pin.
  Future<MokuroDriveFile?> folder(String id) => _withDrive((drive) async {
        _requireId(id);
        try {
          final item = _DriveItem(await drive.json('/$id', {
            'fields': _itemFields,
            'supportsAllDrives': 'true',
          }));
          if (item.id != id || item.trashed || !item.isFolder) return null;
          return item.entry;
        } on _DriveNotFound {
          return null;
        }
      });

  /// Publishes a complete volume under an existing Documents/Mokuro directory.
  ///
  /// Use a dedicated client: cancellation or an asset failure can close it.
  Future<File> importVolume(
    MokuroDriveFile selected,
    Directory destinationRoot, {
    void Function(int received, int? total)? onProgress,
    void Function(void Function())? registerCancel,
  }) async {
    const cancellation = FormatException('The Google Drive import was cancelled.');
    var active = true;
    var cancelled = false;
    void checkCancelled() {
      if (cancelled) throw cancellation;
    }

    try {
      registerCancel?.call(() {
        if (!active || cancelled) return;
        cancelled = true;
        _client.close();
      });
      return await _withDrive((drive) async {
        checkCancelled();
        if (selected.isFolder || !_htmlName(selected.name)) {
          throw const FormatException('Select a Mokuro .html file from Drive.');
        }
        _requireId(selected.id);
        onProgress?.call(0, null);
        final item = _DriveItem(await drive.json('/${selected.id}', {
          'fields': _downloadFields,
          'supportsAllDrives': 'true',
        }));
        if (item.id != selected.id || item.name != selected.name ||
            item.trashed || !item.isHtml) {
          throw const FormatException(
            'The selected Drive HTML changed. Select it again in the picker.',
          );
        }
        final parent = item.parents;
        if (parent is! List || parent.length != 1 || !_validId(parent.single)) {
          throw const FormatException(
            'The HTML must be in a Drive folder with its Mokuro page images.',
          );
        }
        _requireSafeName(item.name);
        final plan = _ImportPlan();
        final volume = plan.add([item.name], _AssetKind.html);
        volume.blob = item.blob(maxBytes: _maxHtmlBytes);
        final root = destinationRoot.absolute;
        if (await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          throw FileSystemException('Missing Mokuro destination directory', root.path);
        }
        final staging = await root.createTemp('.drive-import-');
        try {
          final htmlFile = File(p.join(staging.path, item.name));
          final htmlBlob = volume.blob!;
          var received = 0;
          int? total;
          final reportBytes = onProgress == null
              ? null
              : (int length) {
                  received += length;
                  onProgress(received, total);
                };
          await drive.download(htmlBlob, htmlFile, onBytes: reportBytes);
          final htmlBytes = await htmlFile.readAsBytes();
          final htmlHash = sha256.convert(htmlBytes).toString();
          plan.addReferences(htmlBytes);
          await plan.resolve(drive, htmlBlob, parent.single as String);
          checkCancelled();
          final totalBytes = plan.totalBytes;
          total = totalBytes;
          onProgress?.call(htmlBlob.size, totalBytes);
          final fingerprint = sha256.convert(utf8.encode(jsonEncode([
            item.id,
            htmlHash,
            for (final entry in plan.entries.entries)
              if (entry.value.blob case final blob?)
                [entry.key, blob.size, blob.md5],
          ])));
          final prefix = p.join(root.path, 'ZIP-DRIVE-$fingerprint');
          var downloaded = false;
          for (var attempt = 0; attempt < _maxCopies; attempt++) {
            checkCancelled();
            final path = attempt == 0 ? prefix : '$prefix-$attempt';
            final type = await FileSystemEntity.type(path, followLinks: false);
            if (type != FileSystemEntityType.notFound) {
              if (type == FileSystemEntityType.directory &&
                  await _matchesCopy(drive, path, plan, htmlHash)) {
                checkCancelled();
                if (received < totalBytes) {
                  onProgress?.call(totalBytes, totalBytes);
                }
                return File(p.join(path, item.name));
              }
              // Do not overwrite a damaged or user-modified copy: its path can
              // still be in the reading history.
              continue;
            }
            if (!downloaded) {
              await plan.materialize(drive, staging.path, onBytes: reportBytes);
              downloaded = true;
            }
            if (await FileSystemEntity.type(path, followLinks: false) !=
                FileSystemEntityType.notFound) {
              attempt--;
              continue;
            }
            checkCancelled();
            try {
              final published = await staging.rename(path);
              return File(p.join(published.path, item.name));
            } on FileSystemException {
              // An overlapping import can publish the same edition first.
              if (await FileSystemEntity.type(path, followLinks: false) ==
                  FileSystemEntityType.notFound) {
                rethrow;
              }
              attempt--;
            }
          }
          throw const FormatException('No unused Mokuro destination was available.');
        } finally {
          if (await staging.exists()) {
            await staging.delete(recursive: true);
          }
        }
      }, checkCancelled: checkCancelled);
    } catch (_) {
      checkCancelled();
      rethrow;
    } finally {
      active = false;
    }
  }

  Future<T> _withDrive<T>(
    Future<T> Function(_DriveSession) work, {
    void Function()? checkCancelled,
  }) async {
    checkCancelled?.call();
    final token = await _tokenFor();
    if (token == null || token.isEmpty) {
      throw const FormatException('Connect Google Drive to open private Mokuro files.');
    }
    try {
      return await work(_DriveSession(_client, token, checkCancelled));
    } on TimeoutException {
      throw const FormatException('Google Drive timed out. Try again.');
    } on http.ClientException {
      throw const FormatException('Could not connect to Google Drive. Try again.');
    } on SocketException {
      throw const FormatException('Could not connect to Google Drive. Try again.');
    } on HttpException {
      throw const FormatException('Could not complete the Google Drive download.');
    }
  }

  void close() => _client.close();
}

class _DriveNotFound extends FormatException {
  const _DriveNotFound()
      : super('A Mokuro file or folder was not found in Google Drive.');
}

class _DriveSession {
  _DriveSession(this._client, this._token, this._checkCancelled);

  final http.Client _client;
  final String _token;
  final void Function()? _checkCancelled;
  final _elapsed = Stopwatch()..start();

  Duration get timeout {
    _checkCancelled?.call();
    final remaining = _importTimeout - _elapsed.elapsed;
    if (remaining <= Duration.zero) throw TimeoutException('Drive import');
    return remaining < _idleTimeout ? remaining : _idleTimeout;
  }

  void abort() => _client.close();

  Future<http.StreamedResponse> _get(String suffix, Map<String, String> query) async {
    final request = http.Request('GET', Uri.https(_host, '$_files$suffix', query))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer $_token';
    final limit = timeout;
    final pending = _client.send(request);
    final response = await pending.timeout(limit, onTimeout: () {
      // A timed-out request can receive its headers after the caller has left.
      unawaited(pending.then<void>(
        (lateResponse) => lateResponse.stream.listen(null).cancel(),
        onError: (Object _) {},
      ).catchError((Object _) {}));
      throw TimeoutException('Drive request');
    });
    if (response.statusCode == 200) return response;
    await response.stream.listen(null).cancel();
    if (response.statusCode == 404) throw const _DriveNotFound();
    throw FormatException(switch (response.statusCode) {
      401 => 'Google Drive authorization expired. Reconnect and try again.',
      403 => 'Google Drive did not allow this download. Check the file permissions.',
      429 => 'Google Drive is busy. Try again later.',
      _ => 'Google Drive could not complete the request.',
    });
  }

  Future<Map<String, dynamic>> json(
    String suffix,
    Map<String, String> query,
  ) async {
    final response = await _get(suffix, query);
    final body = BytesBuilder(copy: false);
    await for (final chunk in response.stream.timeout(timeout)) {
      timeout;
      if (chunk.length > _maxJsonBytes - body.length) {
        throw const FormatException('The Google Drive file listing is too large.');
      }
      body.add(chunk);
    }
    try {
      final value = jsonDecode(utf8.decode(body.takeBytes()));
      if (value is Map<String, dynamic>) return value;
    } on FormatException {
      // Don't expose response bodies to the user.
    }
    throw const FormatException('Google Drive returned invalid file details.');
  }

  Future<({List<_DriveItem> items, String? next})> folder(
    String id, {
    String? pageToken,
    bool forImport = false,
  }) async {
    _requireId(id);
    return list(
      "'$id' in parents and trashed = false",
      pageToken: pageToken,
      forImport: forImport,
    );
  }

  Future<({List<_DriveItem> items, String? next})> list(
    String query, {
    String? pageToken,
    bool forImport = false,
  }) async {
    if (pageToken != null && (pageToken.isEmpty || pageToken.length > 8192)) {
      throw const FormatException('The Google Drive page token is invalid.');
    }
    final fields = forImport ? _downloadFields : _itemFields;
    final value = await json('', {
      'q': query,
      'spaces': 'drive',
      'fields': 'nextPageToken,incompleteSearch,files($fields)',
      'pageSize': forImport ? '1000' : '100',
      if (!forImport) 'orderBy': 'folder,name_natural',
      'supportsAllDrives': 'true',
      'includeItemsFromAllDrives': 'true',
      if (pageToken != null) 'pageToken': pageToken,
    });
    final files = value['files'];
    final next = value['nextPageToken'];
    if (value['incompleteSearch'] == true ||
        files is! List ||
        files.length > 1000 ||
        (next != null &&
            (next is! String || next.isEmpty || next.length > 8192 || next == pageToken))) {
      throw const FormatException('Google Drive returned an incomplete file listing.');
    }
    return (items: files.map(_DriveItem.new).toList(), next: next as String?);
  }

  Future<void> download(
    _Blob blob,
    File file, {
    void Function(int)? onBytes,
  }) async {
    final output = await file.open(mode: FileMode.write);
    try {
      final response = await _get('/${blob.id}', {
        'alt': 'media',
        'supportsAllDrives': 'true',
      });
      var size = 0;
      Digest? digest;
      final hash = md5.startChunkedConversion(
        ChunkedConversionSink<Digest>.withCallback((values) => digest = values.single),
      );
      await for (final chunk in response.stream.timeout(timeout)) {
        timeout;
        size += chunk.length;
        if (size > blob.size) _changedDownload();
        hash.add(chunk);
        await output.writeFrom(chunk);
        _checkCancelled?.call();
        if (chunk.isNotEmpty) onBytes?.call(chunk.length);
      }
      hash.close();
      if (size != blob.size || digest.toString() != blob.md5) _changedDownload();
      _checkCancelled?.call();
    } finally {
      await output.close();
    }
  }
}

class _DriveItem {
  _DriveItem(Object? value) {
    if (value is! Map<String, dynamic> || !_validId(value['id']) ||
        value['name'] is! String || value['mimeType'] is! String) {
      throw const FormatException('Google Drive returned invalid file details.');
    }
    _value = value;
  }
  late final Map<String, dynamic> _value;
  String get id => _value['id'] as String;
  String get name => _value['name'] as String;
  String get mimeType => _value['mimeType'] as String;
  Object? get parents => _value['parents'];
  bool get trashed => _value['trashed'] == true;
  bool get starred => _value['starred'] == true;
  bool get isFolder => mimeType == _folderMime;
  bool get isHtml => !mimeType.startsWith(_googleMimePrefix) && _htmlName(name);
  MokuroDriveFile get entry => MokuroDriveFile(
        id: id,
        name: name,
        isFolder: isFolder,
        starred: starred,
      );

  _Blob blob({required int maxBytes}) {
    final rawSize = _value['size'];
    final size = rawSize is String ? int.tryParse(rawSize) : null;
    final checksum = _value['md5Checksum'];
    if (mimeType.startsWith(_googleMimePrefix) || size == null || size < 0 ||
        checksum is! String || !_md5.hasMatch(checksum)) {
      throw FormatException('“$name” is not a downloadable Drive file.');
    }
    if (size > maxBytes) {
      throw FormatException('“$name” is too large for a Mokuro import.');
    }
    return (id: id, size: size, md5: checksum);
  }
}

typedef _Blob = ({String id, int size, String md5});

enum _AssetKind { html, image, script, style }

class _Node {
  _Node(this.name, this.kind);
  final String name;
  final _AssetKind? kind;
  final children = <String, _Node>{};
  _Blob? blob;
}

class _ImportPlan {
  final _resolvedIds = <String>{};
  final _root = _Node('', null);
  final entries = <String, _Node>{};
  var _folderPages = 0;
  var _bytes = 0;
  int get totalBytes => _bytes;

  _Node add(List<String> parts, _AssetKind kind) {
    var node = _root;
    var path = '';
    for (var i = 0; i < parts.length; i++) {
      final name = parts[i];
      final key = name.toLowerCase();
      final wantedKind = i == parts.length - 1 ? kind : null;
      path = path.isEmpty ? name : '$path/$name';
      final existing = node.children[key];
      if (existing != null) {
        if (existing.name != name || existing.kind != wantedKind) {
          throw FormatException('The Mokuro HTML uses conflicting paths for “$path”.');
        }
        node = existing;
      } else {
        if (entries.length >= _maxPaths) {
          throw const FormatException('The Mokuro volume has too many assets.');
        }
        final child = _Node(name, wantedKind);
        node.children[key] = child;
        entries[path] = child;
        node = child;
      }
    }
    return node;
  }

  void addReferences(List<int> htmlBytes) {
    final document = html.parse(htmlBytes);
    final pages = mokuroPageImageReferences(document);
    if (pages == null) {
      throw const FormatException('The selected file is not a supported Mokuro HTML.');
    }
    for (final page in pages) {
      add(_relativeParts(page), _AssetKind.image);
    }
    for (final script in document.querySelectorAll('script[src]')) {
      _addOptional(script.attributes['src']!, _AssetKind.script);
    }
    for (final link in document.querySelectorAll('link[rel][href]')) {
      final rel = link.attributes['rel']!.toLowerCase().split(RegExp(r'\s+'));
      if (rel.contains('stylesheet')) {
        _addOptional(link.attributes['href']!, _AssetKind.style);
      }
    }
  }

  void _addOptional(String reference, _AssetKind kind) {
    final url = reference.trim();
    if (url.isEmpty || _isAbsolute(url)) return;
    final parts = _relativeParts(url);
    final extension = p.extension(parts.last).toLowerCase();
    final supported = switch (kind) {
      _AssetKind.script => extension == '.js' || extension == '.mjs',
      _AssetKind.style => extension == '.css',
      _ => false,
    };
    if (!supported) {
      throw FormatException('The Mokuro HTML uses an unsupported asset: “$url”.');
    }
    add(parts, kind);
  }

  Future<void> resolve(_DriveSession drive, _Blob volume, String parentId) async {
    _bytes = volume.size;
    _resolvedIds.addAll([volume.id, parentId]);
    await _resolveFolder(drive, _root, parentId, '');
  }

  Future<void> _resolveFolder(
    _DriveSession drive,
    _Node folder,
    String id,
    String prefix,
  ) async {
    final matches = <_Node, _DriveItem>{};
    // Scan each needed folder once, rather than making one list call per image.
    final tokens = <String>{};
    String? token;
    do {
      if (++_folderPages > _maxFolderPages || (token != null && !tokens.add(token))) {
        throw const FormatException('The Mokuro asset folders have too many Drive pages.');
      }
      final page = await drive.folder(id, pageToken: token, forImport: true);
      for (final item in page.items) {
        final child = folder.children[item.name.toLowerCase()];
        if (child == null || child.name != item.name ||
            child.kind == _AssetKind.html || item.trashed) {
          continue;
        }
        final parents = item.parents;
        if (parents is! List || parents.length != 1 || parents.single != id ||
            matches.containsKey(child) || !_resolvedIds.add(item.id)) {
          throw FormatException('Google Drive could not uniquely locate “$prefix${child.name}”.');
        }
        matches[child] = item;
      }
      token = page.next;
    } while (token != null);
    for (final child in folder.children.values) {
      if (child.kind == _AssetKind.html) continue;
      final path = '$prefix${child.name}';
      final item = matches[child];
      if (item == null || item.isFolder != (child.kind == null)) {
        throw FormatException('Missing Mokuro asset “$path” next to the HTML in Drive.');
      }
      if (child.kind == null) {
        await _resolveFolder(drive, child, item.id, '$path/');
      } else {
        final blob = item.blob(maxBytes: child.kind == _AssetKind.image
            ? _maxVolumeBytes
            : _maxHtmlBytes);
        if (blob.size > _maxVolumeBytes - _bytes) {
          throw const FormatException('The Mokuro volume exceeds the 2 GiB download limit.');
        }
        child.blob = blob;
        _bytes += blob.size;
      }
    }
  }

  Future<void> materialize(
    _DriveSession drive,
    String staging, {
    void Function(int)? onBytes,
  }) async {
    // The plan adds parents before their children. Create the tree before
    // any worker opens a file, so workers never race to create a directory.
    for (final MapEntry(key: path, value: node) in entries.entries) {
      if (node.kind != null) {
        continue;
      }
      drive.timeout;
      final directory = Directory(p.join(staging, path));
      if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw _conflictingPath(path);
      }
      await directory.create();
    }

    final assets = entries.entries
        .where((entry) => entry.value.blob != null &&
            entry.value.kind != _AssetKind.html)
        .iterator;
    AsyncError? failure;

    Future<void> worker() async {
      try {
        // No await between advancing the shared iterator and claiming an asset.
        while (failure == null && assets.moveNext()) {
          final MapEntry(key: path, value: node) = assets.current;
          drive.timeout;
          final output = File(p.join(staging, path));
          try {
            // Reserve atomically: different Drive names can collide on a
            // case- or normalization-insensitive local filesystem.
            await output.create(exclusive: true);
          } on PathExistsException {
            throw _conflictingPath(path);
          }
          if (failure != null) {
            return;
          }
          await drive.download(node.blob!, output, onBytes: onBytes);
          if (node.kind == _AssetKind.image && !isMokuroPageImage(output.path)) {
            throw FormatException('“$path” is not a supported Mokuro page image.');
          }
        }
      } catch (error, stack) {
        if (failure == null) {
          failure = AsyncError(error, stack);
          drive.abort();
        }
      }
    }

    // Join all workers before the importer deletes staging or publishes it.
    await Future.wait([for (var i = 0; i < _assetWorkers; i++) worker()]);
    if (failure case final error?) {
      Error.throwWithStackTrace(error.error, error.stackTrace);
    }
  }

  static FormatException _conflictingPath(String path) =>
      FormatException('The Mokuro HTML uses conflicting paths for “$path”.');
}

Future<bool> _matchesCopy(
  _DriveSession drive,
  String path,
  _ImportPlan plan,
  String htmlHash,
) async {
  try {
    var count = 0;
    await for (final entity in Directory(path).list(recursive: true, followLinks: false)) {
      drive.timeout;
      final relative = p.split(p.relative(entity.path, from: path)).join('/');
      final expected = plan.entries[relative];
      if (expected == null) return false;
      final blob = expected.blob;
      if (blob == null) {
        if (entity is! Directory) return false;
      } else {
        if (entity is! File || await entity.length() != blob.size) return false;
        final isHtml = expected.kind == _AssetKind.html;
        final digest = await (isHtml ? sha256 : md5)
            .bind(entity.openRead())
            .first;
        if (digest.toString() != (isHtml ? htmlHash : blob.md5)) return false;
      }
      count++;
    }
    return count == plan.entries.length;
  } on FileSystemException {
    return false;
  }
}

bool _validId(Object? id) => id is String && _driveId.hasMatch(id);
bool _htmlName(String name) => name.toLowerCase().endsWith('.html');
bool _isAbsolute(String value) => value.startsWith('/') || _scheme.hasMatch(value);

void _requireId(String id) {
  if (!_validId(id)) throw const FormatException('The Google Drive file ID is invalid.');
}

void _requireSafeName(String name) {
  if (name.isEmpty || name.endsWith('.') || name.endsWith(' ') ||
      _unsafeName.hasMatch(name) ||
      (name.length > 85 && utf8.encode(name).length > 255) ||
      (Platform.isWindows &&
          (_windowsDevice.hasMatch(name) || _windowsUnsafe.hasMatch(name)))) {
    throw const FormatException('The Mokuro HTML uses an unsafe file or folder name.');
  }
}

List<String> _relativeParts(String value) {
  final raw = value.trim();
  if (_isAbsolute(raw) || raw.contains('?') || raw.contains('#') ||
      raw.length > 4096) {
    throw const FormatException('Mokuro assets must use relative paths next to the HTML.');
  }
  final parts = <String>[];
  for (final part in raw.split('/')) {
    if (part == '.') continue;
    final String decoded;
    try {
      decoded = Uri.decodeComponent(part);
    } on ArgumentError {
      throw const FormatException('The Mokuro HTML contains an invalid URL escape.');
    } on FormatException {
      throw const FormatException('The Mokuro HTML contains an invalid URL escape.');
    }
    _requireSafeName(decoded);
    parts.add(decoded);
  }
  if (parts.isEmpty || raw.endsWith('/.') || parts.length > 32 ||
      parts.join('/').length > 1024) {
    throw const FormatException('The Mokuro HTML contains an invalid asset path.');
  }
  return parts;
}

Never _changedDownload() {
  throw const FormatException('A Google Drive file changed during download. Try the import again.');
}

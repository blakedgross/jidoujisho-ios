import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:yuuna/src/utils/misc/mokuro_drive_files.dart';

const _token = 'private-drive-token';
const _files = '/drive/v3/files';
const _folderMime = 'application/vnd.google-apps.folder';
const _selected = MokuroDriveFile(
  id: 'volume-id',
  name: '雪 #1.HTML',
  isFolder: false,
);
const _jpeg = [0xff, 0xd8, 0xff, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13];
const _png = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82];
final _script = utf8.encode('console.log("offline Mokuro");');
final _css = utf8.encode('.pageContainer { display: block; }');

Future<void> main() async {
  await _browse();
  final root = await Directory.systemTemp.createTemp('mokuro-drive-files-');
  try {
    await _importAndReuse(await _subdirectory(root, 'success'));
    await _parallelAssets(await _subdirectory(root, 'parallel'));
    await _rejectUnsafeArchives(await _subdirectory(root, 'unsafe'));
    await _rejectUnresolvedAssets(await _subdirectory(root, 'missing'));
    await _rejectBadDownloads(await _subdirectory(root, 'download'));
    await _rejectBadSelection(await _subdirectory(root, 'selection'));
  } finally {
    await root.delete(recursive: true);
  }
  stdout.writeln('Mokuro Drive file checks passed.');
}

Future<void> _browse() async {
  final opaqueToken = 'next+/= token';
  final client = _Client([
    _listing('root', [
      _item('photo', 'cover.png'),
      _item('shortcut', 'Shared.html', mime: 'application/vnd.google-apps.shortcut'),
      _item('doc', 'Notes.HTML', mime: 'application/vnd.google-apps.document'),
      _item('deleted', 'Deleted.html', trashed: true),
    ], next: opaqueToken, browse: true),
    _listing('root', [
      _item('folder', 'My Manga', mime: _folderMime),
      _item('bin', 'Private Volume.HTML'),
      _item('htm', 'Other.htm', mime: 'text/html'),
    ], page: opaqueToken, browse: true),
    _listing('folder', [], browse: true),
    _starredListing([
      _item('folder', 'My Manga', mime: _folderMime, starred: true),
      _item('file', 'Starred.html', starred: true),
      _item('deletedFolder', 'Deleted', mime: _folderMime, starred: true, trashed: true),
      _item('unstarredFolder', 'Unstarred', mime: _folderMime),
    ], next: opaqueToken),
    _starredListing([], page: opaqueToken),
    _folderMetadata('folder', _item('folder', 'My Manga', mime: _folderMime, starred: true)),
    _folderMetadata('missing', {}, status: 404),
    _folderMetadata('forbidden', {}, status: 403),
    _folderMetadata('trashed', _item('trashed', 'Deleted', mime: _folderMime, trashed: true)),
    _folderMetadata('file', _item('file', 'Not a folder.html')),
  ]);
  final drive = MokuroDriveFiles(tokenFor: () async => _token, client: client);
  try {
    final first = await drive.list(folderId: 'root');
    _expect(first.entries.isEmpty && first.nextPageToken == opaqueToken,
        'filtered empty page retains its opaque continuation token');
    final second = await drive.list(folderId: 'root', pageToken: first.nextPageToken);
    _expect(second.nextPageToken == null && second.entries.length == 2,
        'only directories and binary case-insensitive .html entries are offered');
    _expect(second.entries[0].isFolder && second.entries[0].name == 'My Manga',
        'folder can be opened by id');
    _expect(!second.entries[1].isFolder && second.entries[1].id == 'bin',
        'HTML is selectable even as application/octet-stream');
    final folder = await drive.list(folderId: second.entries[0].id);
    _expect(folder.entries.isEmpty, 'empty Drive directory');
    _expect(!_selected.starred && !second.entries[0].starred, 'missing starred metadata defaults to false');
    final starred = await drive.listStarred();
    _expect(starred.entries.single.id == 'folder' &&
        starred.entries.single.starred && starred.nextPageToken == opaqueToken,
        'Starred lists only starred folders and preserves the page token');
    final starredEnd = await drive.listStarred(pageToken: starred.nextPageToken);
    _expect(starredEnd.entries.isEmpty && starredEnd.nextPageToken == null,
        'Starred supports paging');
    _expect((await drive.folder('folder'))?.name == 'My Manga', 'validate a saved folder');
    _expect(await drive.folder('missing') == null, 'missing saved folder');
    await _format(() => drive.folder('forbidden'), 'permissions');
    _expect(await drive.folder('trashed') == null, 'trashed saved folder');
    _expect(await drive.folder('file') == null, 'saved ID is not a folder');
    await _format(() => drive.list(folderId: "root' or trashed = true"), 'ID');
    client.expectDone();
  } finally {
    drive.close();
  }
  _expect(client.closed, 'close releases HTTP client');

  final signedOutClient = _Client([]);
  final signedOut = MokuroDriveFiles(tokenFor: () async => null, client: signedOutClient);
  try {
    await _format(() => signedOut.list(folderId: 'root'), 'Connect Google Drive');
    signedOutClient.expectDone();
  } finally {
    signedOut.close();
  }
}

Future<void> _importAndReuse(Directory root) async {
  final bytes = _html([
    './_ocr data/chapter%201/Page%2001.JPG',
    '_ocr%20data/chapter 1/%E9%9B%AA%2302.png',
    '_ocr%20data/chapter%201/Page%2001.JPG',
  ], head: '''
<script src="./assets/legacy.js"></script>
<link href="assets/Reader%20Layout.CSS" rel="alternate stylesheet">
<script src="https://not-drive.invalid/never.js"></script>
<link href="//not-drive.invalid/never.css" rel="stylesheet">''');
  List<_Step> plan() => [
        ..._readHtml(bytes),
        _listing('parent', [
          _item('images', '_ocr data', mime: _folderMime, parents: ['parent']),
          _item('unrelated', 'Do Not Download.zip', parents: ['parent']),
        ], next: 'next-root'),
        _listing('parent', [
          _item('dependencies', 'assets', mime: _folderMime, parents: ['parent']),
        ], page: 'next-root'),
        _listing('images', [
          _item('chapter', 'chapter 1', mime: _folderMime, parents: ['images']),
        ]),
        _listing('chapter', [
          _item('png', '雪#02.png', parents: ['chapter'], bytes: _png),
          _item('jpeg', 'Page 01.JPG', parents: ['chapter'], bytes: _jpeg),
          _item('case-variant', 'Page 01.jpg', parents: ['chapter'], bytes: _png),
        ]),
        _listing('dependencies', [
          _item('js', 'legacy.js', parents: ['dependencies'], bytes: _script),
          _item('css', 'Reader Layout.CSS', parents: ['dependencies'], bytes: _css),
        ]),
      ];
  List<_Step> assets({bool checkStaging = false}) {
    final remaining = {'jpeg': _jpeg, 'png': _png, 'js': _script, 'css': _css};
    return List.filled(remaining.length, (request) {
      if (checkStaging) {
        final local = root.listSync();
        _expect(local.length == 1 &&
            p.basename(local.single.path).startsWith('.drive-import-'),
            'no ZIP directory is exposed before all assets are validated');
      }
      final id = request.url.pathSegments.last;
      final bytes = remaining.remove(id);
      _expect(bytes != null, 'each expected asset is requested once');
      return _media(id, bytes!)(request);
    });
  }
  final total = bytes.length + _jpeg.length + _png.length + _script.length + _css.length;
  final progress = <(int, int?)>[];
  final first = await _run([...plan(), ...assets(checkStaging: true)],
      (drive) => drive.importVolume(_selected, root,
          onProgress: (received, total) => progress.add((received, total))));
  _expect(progress.first == (0, null) && progress.contains((bytes.length, null)),
      'metadata and the first HTML transfer do not claim an aggregate total');
  final known = progress.where((event) => event.$2 != null).toList();
  _expect(known.first == (bytes.length, total) && known.last == (total, total),
      'aggregate total and progress include the already downloaded HTML');
  for (var i = 1; i < known.length; i++) {
    _expect(known[i].$1 > known[i - 1].$1 && known[i].$2 == total,
        'asset progress advances with writes and keeps the aggregate total');
  }
  final firstDir = first.parent.path;
  _expect(p.basename(firstDir).startsWith('ZIP-'), 'shared Mokuro archive scope');
  _expect(p.basename(first.path) == _selected.name, 'exact selected HTML name');
  _expect(_sameBytes(await first.readAsBytes(), bytes), 'exact original HTML bytes');
  _expect(await sha256.bind(first.openRead()).first == sha256.convert(bytes),
      'identical SHA-256 bookmark key');
  final jpeg = File(p.join(firstDir, '_ocr data', 'chapter 1', 'Page 01.JPG'));
  final png = File(p.join(firstDir, '_ocr data', 'chapter 1', '雪#02.png'));
  _expect(_sameBytes(await jpeg.readAsBytes(), _jpeg), 'encoded and raw spaces');
  _expect(_sameBytes(await png.readAsBytes(), _png), 'encoded unicode and percent-escaped #');
  _expect(_sameBytes(await File(p.join(firstDir, 'assets', 'legacy.js')).readAsBytes(), _script),
      'optional local script');
  _expect(_sameBytes(await File(p.join(firstDir, 'assets', 'Reader Layout.CSS')).readAsBytes(), _css),
      'optional local stylesheet');

  progress.clear();
  final same = await _run(plan(), (drive) => drive.importVolume(_selected, root,
      onProgress: (received, total) => progress.add((received, total))));
  final reused = progress.where((event) => event.$2 != null).toList();
  _expect(reused.length == 2 && reused.first == (bytes.length, total) &&
      reused.last == (total, total), 'verified reuse reports completion without downloading assets');
  _expect(same.path == first.path,
      'unchanged content reuses local history and skips media assets');
  _expect(root.listSync().length == 1, 'no staging remains after reuse');

  final cancellationRoot = await _subdirectory(root, 'cancel-check');
  late void Function() cancel;
  await _run(_readHtml(bytes), (drive) async {
    await _format(() => drive.importVolume(_selected, cancellationRoot,
        registerCancel: (callback) => cancel = callback,
        onProgress: (received, _) {
          if (received > 0) cancel();
        }), 'cancelled');
  });
  _expect(cancellationRoot.listSync().isEmpty, 'cancelled HTML import removes staging');
  await cancellationRoot.delete();

  final corrupt = [..._jpeg]..[15] = 0;
  await jpeg.writeAsBytes(corrupt);
  final repaired = await _run([...plan(), ...assets()],
      (drive) => drive.importVolume(_selected, root));
  _expect(repaired.path != first.path, 'same-size damaged copy is not reused');
  _expect(_sameBytes(await jpeg.readAsBytes(), corrupt), 'existing local copy never overwritten');
  final repairedAgain = await _run(plan(), (drive) => drive.importVolume(_selected, root));
  _expect(repairedAgain.path == repaired.path, 'valid alternate copy is reused');
  _expect(root.listSync().length == 2, 'only the two published copies remain');
}

Future<void> _parallelAssets(Directory root) async {
  final names = List.generate(9, (i) => 'page-$i.jpg');
  final html = _html(names);
  final plan = [
    ..._readHtml(html),
    _listing('parent', [
      for (final name in names) _item(name.replaceAll('.jpg', ''), name,
          parents: ['parent'], bytes: _jpeg),
    ]),
  ];
  for (final mode in ['success', 'corrupt', 'cancelled']) {
    const workers = 4;
    final target = await _subdirectory(root, mode);
    final started = <String>{};
    final streams = <String, StreamController<List<int>>>{};
    final overlap = Completer<void>();
    final unblocked = Completer<void>();
    var peak = 0;
    var listening = 0;
    var finished = false;
    var releaseAll = false;

    void finishStream(StreamController<List<int>> stream, List<int> bytes) {
      if (!stream.isClosed) {
        stream.add(bytes);
        unawaited(stream.close());
      }
    }

    http.StreamedResponse media(http.Request request) {
      final id = request.url.pathSegments.last;
      _expect(started.add(id), 'concurrent workers never claim the same asset');
      _expect(request.url.queryParameters['alt'] == 'media', 'transfer uses media API');
      final stream = StreamController<List<int>>(
        onListen: () {
          listening++;
          if (listening > peak) {
            peak = listening;
          }
          if (listening == workers && !overlap.isCompleted) {
            overlap.complete();
          }
          if (started.length > workers && !unblocked.isCompleted) {
            unblocked.complete();
          }
        },
        onCancel: () {
          listening--;
        },
      );
      streams[id] = stream;
      if (releaseAll) {
        finishStream(stream, _jpeg);
      }
      return http.StreamedResponse(stream.stream, HttpStatus.ok);
    }

    void closeStreams() {
      for (final stream in streams.values) {
        if (!stream.isClosed) {
          unawaited(stream.close());
        }
      }
    }

    final client = _Client(
      [...plan, ...List<_Step>.filled(mode == 'success' ? names.length : workers, media)],
      onClose: closeStreams,
    );
    final drive = MokuroDriveFiles(tokenFor: () async => _token, client: client);
    late void Function() cancel;
    final progress = <(int, int?)>[];
    final import = drive.importVolume(_selected, target,
        registerCancel: (callback) => cancel = callback,
        onProgress: (received, total) => progress.add((received, total)));
    final result = (mode == 'success'
        ? import.then<void>((file) {
            _expect(file.parent.listSync().length == names.length + 1,
                'published volume contains every concurrently downloaded page');
          })
        : _format(() => import,
            mode == 'corrupt' ? 'changed during download' : 'cancelled'))
        .whenComplete(() => finished = true);
    // Install the result observer before driving the streams so unexpected
    // failures also wake the test instead of leaving a gate waiting.
    Future<void> waitFor(Future<void> gate) async {
      await Future.any([gate, result]).timeout(const Duration(seconds: 2));
      _expect(!finished, 'import cannot finish while required assets are held');
    }

    try {
      await waitFor(overlap.future);
      _expect(started.length == workers, 'four and only four requests start while streams are held');
      _expect(target.listSync().every((entry) => p.basename(entry.path).startsWith('.drive-import-')),
          'no partial volume is published');
      if (mode == 'cancelled') {
        cancel();
      } else if (mode == 'corrupt') {
        finishStream(streams.values.last, [..._jpeg, 99]);
      } else {
        // Finish a later request; its worker must immediately claim the next
        // page even though the first request and its siblings remain pending.
        finishStream(streams.values.last, _jpeg);
        await waitFor(unblocked.future);
        for (final stream in streams.values) {
          finishStream(stream, _jpeg);
        }
        releaseAll = true;
      }
      await result.timeout(const Duration(seconds: 2));
      _expect(listening == 0 && peak == workers, 'all workers stop and respect the network limit');
      client.expectDone();
      if (mode == 'success') {
        final known = progress.where((event) => event.$2 != null).toList();
        final bytes = html.length + names.length * _jpeg.length;
        _expect(known.last == (bytes, bytes), 'aggregate progress counts each concurrent byte once');
        for (var i = 1; i < known.length; i++) {
          _expect(known[i].$1 > known[i - 1].$1 && known[i].$2 == bytes,
              'out-of-order requests keep byte progress monotonic');
        }
      } else {
        _expect(client.closed && target.listSync().isEmpty,
            'failure or cancellation aborts other transfers and clears staging');
      }
    } finally {
      drive.close();
      if (!finished) {
        try {
          await result;
        } catch (_) {
          // Preserve the assertion that initiated cleanup.
        }
      }
    }
  }
}

Future<void> _rejectUnsafeArchives(Directory root) async {
  for (final entry in [
    (['../escape.jpg'], '', 'unsafe'),
    (['sub/%2E%2E/escape.jpg'], '', 'unsafe'),
    (['images%2fescape.jpg'], '', 'unsafe'),
    (['images%5cescape.jpg'], '', 'unsafe'),
    (['bad%zz.jpg'], '', 'invalid URL escape'),
    (['https://foreign.invalid/image.jpg'], '', 'relative paths'),
    (['//foreign.invalid/image.jpg'], '', 'relative paths'),
    (['/somewhere.jpg'], '', 'relative paths'),
    (['images/Page.jpg', 'images/page.jpg'], '', 'conflicting paths'),
    (['images.jpg/a.jpg', 'images.jpg'], '', 'conflicting paths'),
    (['images/a.jpg'], '<base href="https://foreign.invalid/">', 'Mokuro HTML'),
    (['images/a.jpg'], '<script src="../bad.js"></script>', 'unsafe'),
    (<String>[], '', 'Mokuro HTML'),
  ]) {
    final (refs, head, message) = entry;
    await _reject(root, _readHtml(_html(refs, head: head)), message);
  }
}

Future<void> _rejectUnresolvedAssets(Directory root) async {
  final html = _html(['page.jpg']);
  final image = _item('image-id', 'page.jpg', parents: ['parent'], bytes: _jpeg);
  await _reject(root, [..._readHtml(html), _listing('parent', [])], 'Missing Mokuro asset');
  await _reject(root, [
    ..._readHtml(html),
    _listing('parent', [
      _item('case-only', 'Page.jpg', parents: ['parent'], bytes: _jpeg),
    ]),
  ], 'Missing Mokuro asset');
  await _reject(root, [
    ..._readHtml(html),
    _listing('parent', [image], next: 'next'),
    _listing('parent', [
      _item('duplicate', 'page.jpg', parents: ['parent'], bytes: _jpeg),
    ], page: 'next'),
  ], 'uniquely locate');
  await _reject(root, [
    ..._readHtml(html),
    _listing('parent', [
      _item('outside', 'page.jpg', parents: ['different-folder'], bytes: _jpeg),
    ]),
  ], 'uniquely locate');
  await _reject(root, [
    ..._readHtml(html),
    _listing('parent', [
      _item('shortcut', 'page.jpg', parents: ['parent'], mime: 'application/vnd.google-apps.shortcut'),
    ]),
  ], 'not a downloadable Drive file');
  await _reject(root, [
    ..._readHtml(html),
    _listing('parent', [
      {...image, 'size': '${2 * 1024 * 1024 * 1024 + 1}'},
    ]),
  ], 'too large');
}

Future<void> _rejectBadDownloads(Directory root) async {
  final html = _html(['page.jpg']);
  final image = _item('image-id', 'page.jpg', parents: ['parent'], bytes: _jpeg);
  List<_Step> needImage() => [..._readHtml(html), _listing('parent', [image])];
  await _reject(root, [...needImage(), _media('image-id', [..._jpeg, 99])], 'changed during download');
  await _reject(root, [...needImage(), _media('image-id', [..._jpeg]..[15] = 0)], 'changed during download');
  await _reject(root, [...needImage(), _media('image-id', _jpeg.sublist(0, 10))], 'changed during download');
  await _reject(root, [
    ...needImage(),
    _media('image-id', [], status: 302, headers: {'location': 'https://foreign.invalid/file'}),
  ], 'could not complete');
  await _reject(root, [
    ..._readHtml(html),
    _listing('parent', [
      _item('fake', 'page.jpg', parents: ['parent'], bytes: _png),
    ]),
    _media('fake', _png),
  ], 'supported Mokuro page image');
}

Future<void> _rejectBadSelection(Directory root) async {
  final bytes = _html(['page.jpg']);
  await _reject(root, [
    _metadata({..._volume(bytes), 'name': 'Renamed.html'}),
  ], 'Select it again');
  await _reject(root, [
    _metadata({..._volume(bytes), 'parents': <String>[]}),
  ], 'must be in a Drive folder');
  await _reject(root, [
    _metadata(_volume(bytes), status: 403),
  ], 'file permissions');
}

Future<void> _reject(Directory root, List<_Step> steps, String message) async {
  await _run(steps, (drive) => _format(() => drive.importVolume(_selected, root), message));
  _expect(root.listSync().isEmpty, 'failed import leaves no staged or published files');
}

List<_Step> _readHtml(List<int> bytes) => [
      _metadata(_volume(bytes)),
      _media(_selected.id, bytes),
    ];

Map<String, Object> _volume(List<int> bytes) =>
    _item(_selected.id, _selected.name, parents: ['parent'], bytes: bytes);

Map<String, Object> _item(
  String id,
  String name, {
  String mime = 'application/octet-stream',
  List<String>? parents,
  List<int>? bytes,
  bool trashed = false,
  bool starred = false,
}) =>
    {
      'id': id,
      'name': name,
      'mimeType': mime,
      'trashed': trashed,
      if (parents != null) 'parents': parents,
      if (starred) 'starred': true,
      if (bytes != null) ...{
        'size': '${bytes.length}',
        'md5Checksum': md5.convert(bytes).toString(),
      },
    };

List<int> _html(List<String> refs, {String head = ''}) => utf8.encode(
      '\uFEFF<!doctype html>\r\n<html><head>$head</head>\r\n<body>\r\n'
      '<div id="popupAbout">雪</div>\r\n'
      "${refs.map((ref) => '<div class=\"pageContainer\" style=\"background-image: url(\'$ref\');\"></div>').join('\r\n')}"
      '</body>\r\n</html>\r\n',
    );

typedef _Step = http.StreamedResponse Function(http.Request);

_Step _metadata(Map<String, Object> body, {int status = 200}) => (request) {
      _expect(request.url.path == '$_files/${_selected.id}', 'selected file metadata path');
      final query = request.url.queryParameters;
      _expect(query['fields']?.contains('parents,size,md5Checksum') ?? false,
          'selected metadata includes parent and integrity fields');
      _expect(query['alt'] == null, 'metadata is not media');
      return _response(utf8.encode(jsonEncode(body)), status);
    };

_Step _listing(
  String folder,
  List<Map<String, Object>> items, {
  String? page,
  String? next,
  bool browse = false,
}) =>
    (request) {
      final query = request.url.queryParameters;
      _expect(request.url.path == _files && query['spaces'] == 'drive', 'Drive list endpoint');
      _expect(query['q'] == "'$folder' in parents and trashed = false", 'only expected folder');
      _expect(query['pageToken'] == page, 'opaque continuation passed as query data');
      _expect(query['orderBy'] == (browse ? 'folder,name_natural' : null), 'browse order');
      _expect(query['fields']?.contains('md5Checksum') == !browse, 'import vs browse metadata');
      return _response(utf8.encode(jsonEncode({
        'files': items,
        if (next != null) 'nextPageToken': next,
      })), 200);
    };

_Step _starredListing(List<Map<String, Object>> items, {String? page, String? next}) =>
    (request) {
      final query = request.url.queryParameters;
      _expect(request.url.path == _files && query['spaces'] == 'drive', 'Starred list endpoint');
      _expect(query['q'] == "starred = true and trashed = false and mimeType = '$_folderMime'",
          'Drive filters Starred to folders');
      _expect(query['pageToken'] == page, 'Starred forwards the opaque page token');
      _expect(query['fields']?.contains('starred') ?? false, 'includes starred metadata');
      return _response(utf8.encode(jsonEncode({
        'files': items,
        if (next != null) 'nextPageToken': next,
      })), 200);
    };

_Step _folderMetadata(String id, Map<String, Object> item, {int status = 200}) =>
    (request) {
      _expect(request.url.path == '$_files/$id', 'saved folder metadata endpoint');
      return _response(utf8.encode(jsonEncode(item)), status);
    };

_Step _media(
  String id,
  List<int> bytes, {
  int status = 200,
  Map<String, String> headers = const {},
}) =>
    (request) {
      _expect(request.url.path == '$_files/$id', 'expected Drive file: $id');
      _expect(request.url.queryParameters['alt'] == 'media', 'Drive media endpoint');
      return _response(bytes, status, headers: headers);
    };

http.StreamedResponse _response(
  List<int> bytes,
  int status, {
  Map<String, String> headers = const {},
}) =>
    http.StreamedResponse(
      Stream.fromIterable([bytes.take(7).toList(), bytes.skip(7).toList()]),
      status,
      headers: headers,
    );

class _Client extends http.BaseClient {
  _Client(this._steps, {this.onClose});
  final List<_Step> _steps;
  var _next = 0;
  var closed = false;
  final void Function()? onClose;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is! http.Request) throw StateError('Expected http.Request.');
    _expect(request.method == 'GET', 'read-only Drive API');
    _expect(request.url.scheme == 'https' && request.url.authority == 'www.googleapis.com',
        'OAuth token sent only to Google Drive HTTPS endpoint');
    _expect(!request.followRedirects, 'no redirect fetching');
    _expect(request.headers['Authorization'] == 'Bearer $_token', 'OAuth bearer used');
    _expect(_next < _steps.length, 'unexpected request: ${request.url}');
    return _steps[_next++](request);
  }

  void expectDone() => _expect(_next == _steps.length, 'all expected requests happened');

  @override
  void close() {
    if (!closed) {
      closed = true;
      onClose?.call();
    }
  }
}

Future<T> _run<T>(List<_Step> steps, Future<T> Function(MokuroDriveFiles) work) async {
  final client = _Client(steps);
  final drive = MokuroDriveFiles(tokenFor: () async => _token, client: client);
  try {
    final result = await work(drive);
    client.expectDone();
    return result;
  } finally {
    drive.close();
  }
}

Future<Directory> _subdirectory(Directory root, String name) =>
    Directory(p.join(root.path, name)).create();

Future<void> _format<T>(FutureOr<T> Function() work, String message) async {
  try {
    await work();
  } on FormatException catch (error) {
    _expect(error.message.contains(message), 'expected $message, got ${error.message}');
    return;
  }
  throw StateError('Expected FormatException: $message');
}

bool _sameBytes(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var i = 0; i < left.length; i++) {
    if (left[i] != right[i]) return false;
  }
  return true;
}

void _expect(bool condition, String message) {
  if (!condition) throw StateError(message);
}

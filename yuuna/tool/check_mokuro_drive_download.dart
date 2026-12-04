import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:yuuna/src/utils/misc/mokuro_drive_download.dart';

final _start = mokuroDriveDownloadUri(
  'https://drive.google.com/file/d/Test_ID-1/view?usp=sharing&resourcekey=0-key',
);
const _zip = [0x50, 0x4b, 0x03, 0x04, 42, 43];
const _content = ContentTypeValue.binary;

Future<void> main() async {
  _expect(_start.toString() ==
      'https://drive.usercontent.google.com/download?id=Test_ID-1&export=download&resourcekey=0-key');
  for (final path in ['open', 'uc']) {
    _expect(mokuroDriveDownloadUri('https://drive.google.com/$path?id=Test_ID-1')
            .queryParameters['id'] ==
        'Test_ID-1');
  }
  for (final (link, message) in [
    ('http://drive.google.com/open?id=ID', 'HTTPS'),
    ('https://drive.google.com.evil.test/open?id=ID', 'HTTPS'),
    ('https://evil.test@drive.google.com/open?id=ID', 'HTTPS'),
    ('https://drive.google.com:444/open?id=ID', 'HTTPS'),
    ('https://drive.google.com/drive/u/0/folders/ID', 'folders'),
    ('https://drive.google.com/open?id=first&id=second', 'ambiguous'),
    ('https://drive.google.com/file/d/a%2Fb/view', 'valid'),
  ]) {
    await _expectFormat(() => mokuroDriveDownloadUri(link), message);
  }

  final staging = await Directory.systemTemp.createTemp('mokuro-drive-check-');
  final output = File('${staging.path}/volume.zip');
  try {
    final cdn = Uri.parse('https://doc-example-docs.googleusercontent.com/archive');
    final confirmed = Uri.https('drive.usercontent.google.com', '/download', {
      'id': 'Test_ID-1',
      'export': 'download',
      'confirm': 't',
      'uuid': 'download-uuid',
      'resourcekey': '0-key',
    });
    final progress = <(int, int?)>[];
    await _download(output, [
      (_start, _Reply.redirect(cdn.toString())),
      (cdn, _Reply.zip(length: _zip.length)),
    ], onProgress: (received, total) => progress.add((received, total)));
    _expect(progress.length == 4 && progress[0] == (0, null) &&
        progress[1] == (0, _zip.length) && progress[2] == (2, _zip.length) &&
        progress[3] == (_zip.length, _zip.length));
    _expect((await output.readAsBytes()).join(',') == _zip.join(','));
    progress.clear();
    await _download(output, [
      (_start, _Reply.html(_confirmation())),
      (confirmed, _Reply.zip()),
    ], onProgress: (received, total) => progress.add((received, total)));
    _expect(progress.length == 3 && progress[0] == (0, null) &&
        progress[1] == (2, null) && progress[2] == (_zip.length, null));
    _expect((await output.readAsBytes()).join(',') == _zip.join(','));
    await output.delete();

    late void Function() cancel;
    await _expectFormat(
      () => _download(output, [(_start, _Reply.zip())],
        registerCancel: (callback) => cancel = callback,
        onProgress: (received, _) {
          if (received > 0) cancel();
        }),
      'cancelled',
    );
    _expect(!await output.exists());

    for (final location in [
      'https://drive.google.com.evil.test/download',
      'http://drive.usercontent.google.com/download',
      'https://drive.usercontent.google.com:444/download',
      'https://elsewhere.googleusercontent.com/download',
      'https://user@drive.usercontent.google.com/download',
    ]) {
      await _expectFormat(
        () => _download(output, [(_start, _Reply.redirect(location))]),
        'unsupported download site',
      );
    }
    await _expectFormat(
      () => _download(output, [
        (_start, _Reply.redirect('https://accounts.google.com/signin')),
      ]),
      'sign-in',
    );
    await _expectFormat(
      () => _download(output, [
        for (var i = 0; i < 6; i++) (_start, _Reply.redirect(_start.toString())),
      ]),
      'too many times',
    );
    await _expectFormat(
      () => _download(output, [(_start, _Reply(status: 403))]),
      'download quota',
    );
    await _expectFormat(
      () => _download(output, [(_start, _Reply(status: 429))]),
      'limited downloads',
    );
    for (final body in [
      '<p>Download quota exceeded</p>',
      _confirmation(id: 'OtherFile'),
      _confirmation(action: 'https://evil.test/download'),
      _confirmation(extra: '<input type="hidden" name="confirm" value="other">'),
      _confirmation(extra: '<input type="hidden" name="resourcekey" value="other">'),
      _confirmation(extra: ' '.padRight(64 * 1024)),
    ]) {
      await _expectFormat(
        () => _download(output, [(_start, _Reply.html(body))]),
        'did not provide a downloadable ZIP',
      );
    }
    await _expectFormat(
      () => _download(output, [
        (_start, _Reply.html(_confirmation())),
        (confirmed, _Reply.html(_confirmation())),
      ]),
      'did not provide a downloadable ZIP',
    );
    await _expectFormat(
      () => _download(output, [
        (_start, _Reply(type: ContentTypeValue.html, contentLength: 64 * 1024 + 1)),
      ]),
      'did not provide a downloadable ZIP',
    );
    await _expectFormat(
      () => _download(output, [(_start, _Reply.zip(length: 1024 * 1024 * 1024 + 1))]),
      '1 GiB',
    );
    await _expectFormat(
      () => _download(output, [(_start, _Reply(chunks: [_OversizedChunk()]))]),
      '1 GiB',
    );
    await _expectFormat(
      () => _download(output, [(_start, _Reply(chunks: [[0x50], [0x4b, 0x03]]))]),
      'did not provide a downloadable ZIP',
    );
    _expect(!output.existsSync());
  } finally {
    await staging.delete(recursive: true);
  }
  stdout.writeln('Mokuro Drive download checks passed.');
}

String _confirmation({
  String action = 'https://drive.usercontent.google.com/download',
  String id = 'Test_ID-1',
  String extra = '',
}) =>
    '<form id="download-form" method="get" action="$action"> '
    '<input type="hidden" name="id" value="$id"> '
    '<input type="hidden" name="export" value="download"> '
    '<input type="hidden" name="confirm" value="t"> '
    '<input type="hidden" name="uuid" value="download-uuid">'
    '$extra</form>';

void _expect(bool condition) {
  if (!condition) {
    throw StateError('Unexpected Drive download result.');
  }
}

Future<void> _expectFormat<T>(FutureOr<T> Function() action, String text) async {
  try {
    await action();
  } on FormatException catch (error) {
    if (!error.message.contains(text)) {
      throw StateError('Expected "$text" in error: $error');
    }
    return;
  }
  throw StateError('Expected FormatException containing "$text".');
}

Future<void> _download(
  File output,
  List<(Uri, _Reply)> script, {
  void Function(int, int?)? onProgress,
  void Function(void Function())? registerCancel,
}) async {
  final client = _Client(script);
  try {
    await HttpOverrides.runZoned(
      () => downloadMokuroDriveArchive(_start, output,
          onProgress: onProgress, registerCancel: registerCancel),
      createHttpClient: (_) => client,
    );
  } finally {
    _expect(client.closed && client.calls == script.length);
  }
}

class _Client implements HttpClient {
  _Client(this.script);

  final List<(Uri, _Reply)> script;
  var calls = 0;
  var closed = false;

  @override
  set connectionTimeout(Duration? value) => _expect(value != null);

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    if (calls >= script.length) {
      throw StateError('Unexpected request to $url');
    }
    final (expected, reply) = script[calls++];
    if (url != expected) {
      throw StateError('Expected request to $expected, got $url');
    }
    return _Request(reply);
  }

  @override
  void close({bool force = false}) {
    _expect(force);
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  _Request(this.reply);

  final _Reply reply;

  @override
  bool followRedirects = true;

  @override
  Future<HttpClientResponse> close() async {
    _expect(!followRedirects);
    return reply;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

enum ContentTypeValue { binary, html }

class _Reply extends StreamView<List<int>> implements HttpClientResponse {
  _Reply({
    int status = 200,
    ContentTypeValue type = _content,
    String? location,
    List<List<int>> chunks = const [],
    this.contentLength = -1,
  })  : statusCode = status,
        headers = _Headers(type, location),
        super(Stream.fromIterable(chunks));

  _Reply.redirect(String location) : this(status: 302, location: location);

  _Reply.html(String body)
      : this(type: ContentTypeValue.html, chunks: [utf8.encode(body)]);

  _Reply.zip({int length = -1})
      : this(contentLength: length, chunks: [_zip.sublist(0, 2), _zip.sublist(2)]);

  @override
  final int statusCode;
  @override
  final HttpHeaders headers;
  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  final int contentLength;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  _Headers(this.type, this.location);

  final ContentTypeValue type;
  final String? location;

  @override
  ContentType get contentType =>
      type == ContentTypeValue.html ? ContentType.html : ContentType.binary;

  @override
  List<String>? operator [](String name) =>
      name == HttpHeaders.locationHeader && location != null ? [location!] : null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _OversizedChunk extends ListBase<int> {
  @override
  int get length => 1024 * 1024 * 1024 + 1;

  @override
  set length(int value) => throw UnsupportedError('immutable');

  @override
  int operator [](int index) => throw StateError('Oversized chunks cannot be read.');

  @override
  void operator []=(int index, int value) => throw UnsupportedError('immutable');
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:http/http.dart' as http;
import 'package:yuuna/src/utils/misc/mokuro_drive_progress_api.dart';

const _token = 'test-access-token';
const _volume = 'abc';
const _hash =
    'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
const _path = '/drive/v3/files';
const _older = '2026-11-01T10:00:00.123456Z';
const _newer = '2026-11-01T10:00:00.123457Z';
const _future = '2026-11-01T10:00:00.123458Z';

Future<void> main() async {
  await _mergeAcrossPages();
  await _updateOnlyOwnRecord();
  await _recoverLostCreateResponse();
  await _rejectRedirectsAndBadListings();
  stdout.writeln('Mokuro Drive progress checks passed.');
}

Future<void> _mergeAcrossPages() async {
  final client = _ScriptedClient([
    _list(files: [
      _file('file-zz', 'writer-z', 50, _older),
      _file('file-a', 'writer-a', 10, _newer),
      _file('wrong-volume', 'writer-m', 999, _future, hash: 'other-volume'),
      _file('unsafe/id', 'writer-z', 400, _future),
      _file('invalid-page', 'writer-z', -1, _future),
      _file('invalid-date', 'writer-z', 600, '2026-11-32T10:00:00.000Z'),
    ], next: 'page+2/='),
    _list(pageToken: 'page+2/=', next: 'page-3'),
    _list(pageToken: 'page-3', files: [
      _file('file-b', 'writer-b', 4, _newer),
      _file('file-z', 'writer-b', 3, _newer),
      _file('file-d', 'writer-b', 2, _newer),
    ]),
  ]);
  final result = await MokuroDriveProgressApi(client: client).latest(
    token: _token,
    volume: _volume,
  );
  _expect(result?.page == 3, 'timestamp, writer, then file ID select the page');
  _expect(result?.writer == 'writer-b', 'winning writer is returned');
  _expect(result?.updatedAt == DateTime.parse(_newer), 'timestamp stays in UTC');
  client.expectDone();
}

Future<void> _updateOnlyOwnRecord() async {
  final client = _ScriptedClient([
    _list(writer: 'writer-a', files: [
      _file('file-z', 'writer-z', 200, _future),
      _file('wrong-volume', 'writer-a', 100, _future, hash: 'other-volume'),
      _file('file-a', 'writer-a', 10, _older),
    ]),
    _mutation('PATCH', '$_path/file-a', {
      'appProperties': {
        'volume': _hash, 'writer': 'writer-a', 'page': '2', 'updatedAt': _newer,
      },
    }),
    _list(writer: 'writer-a', files: [
      _file('file-a', 'writer-a', 10, _older),
    ], next: 'own-page-2'),
    _list(writer: 'writer-a', pageToken: 'own-page-2', files: [
      _file('file-newest', 'writer-a', 2, _newer),
    ]),
    _list(writer: 'writer-a', files: [
      _file('file-a', 'writer-a', 2, _newer),
    ]),
    _list(writer: 'writer-b', files: [
      _file('corrupt', 'writer-b', 9, 'invalid'),
    ]),
    _mutation('PATCH', '$_path/corrupt', {
      'appProperties': {
        'volume': _hash, 'writer': 'writer-b', 'page': '0', 'updatedAt': _newer,
      },
    }),
  ]);
  final api = MokuroDriveProgressApi(client: client);
  await _save(api, 'writer-a', 2, '2026-11-01T11:00:00.123457+01:00');
  await _save(api, 'writer-a', 999, _older);
  await _save(api, 'writer-a', 999, _newer);
  await _save(api, 'writer-b', 0, _newer);
  client.expectDone();
}

Future<void> _recoverLostCreateResponse() async {
  final client = _ScriptedClient([
    _list(writer: 'writer-new', files: [
      _file('file-a', 'writer-a', 200, _future),
    ]),
    _mutation('POST', _path, {
      'name': 'mokuro-reading-progress',
      'parents': ['appDataFolder'],
      'appProperties': {
        'volume': _hash,
        'writer': 'writer-new',
        'page': '8',
        'updatedAt': _newer,
      },
    }, loseResponse: true),
    _list(writer: 'writer-new', files: [
      _file('created', 'writer-new', 8, _newer),
    ]),
    _list(writer: 'writer-new', files: [
      _file('created', 'writer-new', 8, _newer),
    ]),
    _mutation('PATCH', '$_path/created', {
      'appProperties': {
        'volume': _hash, 'writer': 'writer-new', 'page': '9', 'updatedAt': _future,
      },
    }),
  ]);
  final api = MokuroDriveProgressApi(client: client);
  await _expectThrows<http.ClientException>(
    () => _save(api, 'writer-new', 8, _newer),
  );
  await _save(api, 'writer-new', 8, _newer);
  await _save(api, 'writer-new', 9, _future);
  client.expectDone();
}

Future<void> _rejectRedirectsAndBadListings() async {
  final client = _ScriptedClient([
    _list(),
    _list(status: 302, headers: {'location': 'https://other.example/'}),
    _list(writer: 'writer-a', incomplete: true),
    _list(next: 'repeated'),
    _list(pageToken: 'repeated', next: 'repeated'),
  ]);
  final api = MokuroDriveProgressApi(client: client);
  Future<MokuroReadingProgress?> latest() =>
      api.latest(token: _token, volume: _volume);
  _expect(await latest() == null, 'empty listing does not have a snapshot');
  await _expectThrows<http.ClientException>(latest);
  await _expectThrows<FormatException>(
    () => _save(api, 'writer-a', 5, _newer),
  );
  await _expectThrows<FormatException>(latest);
  client.expectDone();
}

Future<void> _save(
  MokuroDriveProgressApi api,
  String writer,
  int page,
  String updatedAt,
) =>
    api.save(
      token: _token,
      volume: _volume,
      writer: writer,
      progress: MokuroReadingProgress(
        page: page,
        updatedAt: DateTime.parse(updatedAt).toLocal(),
      ),
    );

Map<String, Object> _file(
  String id,
  String writer,
  int page,
  String updatedAt, {
  String hash = _hash,
}) =>
    {
      'id': id,
      'appProperties': {
        'volume': hash,
        'writer': writer,
        'page': page.toString(),
        'updatedAt': updatedAt,
      },
    };

typedef _Step = http.StreamedResponse Function(http.Request);

_Step _list({
  String? writer,
  String? pageToken,
  List<Object>? files,
  String? next,
  bool incomplete = false,
  int status = 200,
  Map<String, String> headers = const {},
}) =>
    (request) {
      _expect(request.method == 'GET' && request.url.path == _path, 'list');
      final query = request.url.queryParameters;
      _expect(query.length == (pageToken == null ? 4 : 5), 'list parameters');
      _expect(query['spaces'] == 'appDataFolder', 'list only appDataFolder');
      _expect(query['pageSize'] == '100', 'bounded page size');
      _expect(query['pageToken'] == pageToken, 'pagination token');
      final writerFilter = writer == null
          ? ''
          : " and appProperties has { key='writer' and value='$writer' }";
      _expect(
        query['q'] == "name = 'mokuro-reading-progress' and trashed = false "
            "and appProperties has { key='volume' and value='$_hash' }"
            '$writerFilter',
        'list filters with a hashed volume and optional writer',
      );
      _expect(
        query['fields'] == 'nextPageToken,incompleteSearch,files(id,appProperties)',
        'list requests only progress metadata and pagination state',
      );
      _expect(request.body.isEmpty, 'list sends no body');
      return _response(status, {
        if (files != null) 'files': files,
        if (next != null) 'nextPageToken': next,
        if (incomplete) 'incompleteSearch': true,
      }, headers: headers);
    };

_Step _mutation(
  String method,
  String path,
  Map<String, Object> body, {
  bool loseResponse = false,
}) =>
    (request) {
      _expect(
        request.method == method && request.url.path == path,
        '$method target',
      );
      final query = request.url.queryParameters;
      _expect(
        query.length == 1 && query['fields'] == 'id',
        '$method return fields',
      );
      _expect(
        request.headers['Content-Type'] == 'application/json',
        '$method content type',
      );
      _expect(
        const DeepCollectionEquality().equals(jsonDecode(request.body), body),
        '$method sends only expected metadata',
      );
      if (loseResponse) throw http.ClientException('Lost create response');
      return _response(200, {'id': 'updated'});
    };

http.StreamedResponse _response(
  int status,
  Map<String, Object> body, {
  Map<String, String> headers = const {},
}) =>
    http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      status,
      headers: {'content-type': 'application/json', ...headers},
    );

class _ScriptedClient extends http.BaseClient {
  _ScriptedClient(this._steps);

  final List<_Step> _steps;
  int _next = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is! http.Request) throw StateError('Expected http.Request.');
    _expect(_next < _steps.length, 'unexpected request: ${request.url}');
    _expect(
      request.url.scheme == 'https' &&
          request.url.authority == 'www.googleapis.com',
      'fixed Drive HTTPS host',
    );
    _expect(!request.followRedirects, 'requests do not follow redirects');
    _expect(request.headers['Authorization'] == 'Bearer $_token', 'Bearer token');
    return _steps[_next++](request);
  }

  void expectDone() => _expect(_next == _steps.length, 'all requests observed');
}

void _expect(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<void> _expectThrows<T>(FutureOr<void> Function() action) async {
  try {
    await action();
  } catch (error) {
    if (error is T) return;
    rethrow;
  }
  throw StateError('Expected $T.');
}

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

const _host = 'www.googleapis.com';
const _files = '/drive/v3/files';
const _space = 'appDataFolder';
const _name = 'mokuro-reading-progress';
const _requestTimeout = Duration(seconds: 15);
const _lookupTimeout = Duration(seconds: 45);
final _writerId = RegExp(r'^[A-Za-z0-9_-]{1,100}$');
final _fileId = RegExp(r'^[A-Za-z0-9_-]{1,256}$');

typedef _Record = ({String id, String writer, MokuroReadingProgress? progress});

class MokuroReadingProgress {
  const MokuroReadingProgress({
    required this.page,
    required this.updatedAt,
    this.writer,
  });

  final int page;
  final DateTime updatedAt;

  /// The originating installation ID for snapshots read from Drive.
  final String? writer;
}

/// Stores reading positions as private metadata in Drive's application folder.
class MokuroDriveProgressApi {
  MokuroDriveProgressApi({http.Client? client}) : _client = client;

  final http.Client? _client;

  /// Returns the newest snapshot, breaking time ties by writer and file ID.
  Future<MokuroReadingProgress?> latest({
    required String token,
    required String volume,
  }) async {
    final client = _client ?? http.Client();
    try {
      final record = await _find(client, token, _volumeHash(volume));
      return record?.progress;
    } finally {
      if (_client == null) client.close();
    }
  }

  /// Saves a newer snapshot for this installation without modifying other writers.
  /// Calls for the same writer must be serialized by the caller.
  Future<void> save({
    required String token,
    required String volume,
    required String writer,
    required MokuroReadingProgress progress,
  }) async {
    if (!_writerId.hasMatch(writer)) {
      throw ArgumentError('Invalid Mokuro Drive progress writer.');
    }
    if (progress.page < 0) {
      throw ArgumentError('Mokuro reading progress cannot be negative.');
    }
    final hash = _volumeHash(volume);
    final client = _client ?? http.Client();
    try {
      final record = await _find(client, token, hash, writer: writer);
      final stored = record?.progress;
      if (stored != null && !progress.updatedAt.isAfter(stored.updatedAt)) {
        return;
      }

      final create = record == null;
      final body = <String, Object>{
        if (create) 'name': _name,
        if (create) 'parents': [_space],
        'appProperties': {
          'volume': hash,
          'writer': writer,
          'page': progress.page.toString(),
          'updatedAt': progress.updatedAt.toUtc().toIso8601String(),
        },
      };
      // Do not retry a create blindly. A later save lists its own records first,
      // including a file whose creation succeeded but whose response was lost.
      await _send(
        client,
        token,
        create ? 'POST' : 'PATCH',
        record == null ? _files : '$_files/${record.id}',
        {'fields': 'id'},
        body: body,
      );
    } finally {
      if (_client == null) client.close();
    }
  }

  Future<_Record?> _find(
    http.Client client,
    String token,
    String volume, {
    String? writer,
  }) async {
    final writerFilter = writer == null
        ? ''
        : " and appProperties has { key='writer' and value='$writer' }";
    final query = "name = '$_name' and trashed = false "
        "and appProperties has { key='volume' and value='$volume' }"
        '$writerFilter';
    final seenTokens = <String>{};
    final elapsed = Stopwatch()..start();
    _Record? newest;
    String? pageToken;
    do {
      final remaining = _lookupTimeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('Mokuro Drive progress lookup timed out.');
      }
      final response = await _send(
        client,
        token,
        'GET',
        _files,
        {
          'spaces': _space,
          'q': query,
          'fields': 'nextPageToken,incompleteSearch,files(id,appProperties)',
          'pageSize': '100',
          if (pageToken != null) 'pageToken': pageToken,
        },
        timeout: remaining < _requestTimeout ? remaining : _requestTimeout,
      );
      final data = _decodeListing(response);
      final files = data['files'];
      final next = data['nextPageToken'];
      final incomplete = data['incompleteSearch'];
      if ((files != null && files is! List) ||
          (next != null && next is! String) ||
          (incomplete != null && incomplete != false)) {
        throw const FormatException(
          'Invalid or incomplete Drive progress listing.',
        );
      }
      if (files is List) {
        for (final file in files) {
          final record = _parseRecord(file, volume, writer);
          if (record != null &&
              (newest == null || _compare(record, newest) > 0)) {
            newest = record;
          }
        }
      }
      pageToken = next is String && next.isNotEmpty ? next : null;
      if (pageToken != null && !seenTokens.add(pageToken)) {
        throw const FormatException('Repeated Drive progress page token.');
      }
    } while (pageToken != null);
    return newest;
  }
}

String _volumeHash(String volume) => sha256.convert(utf8.encode(volume)).toString();

_Record? _parseRecord(Object? file, String volume, String? expectedWriter) {
  if (file is! Map<String, dynamic>) return null;
  final id = file['id'];
  final properties = file['appProperties'];
  if (id is! String ||
      !_fileId.hasMatch(id) ||
      properties is! Map<String, dynamic> ||
      properties['volume'] != volume) {
    return null;
  }
  final writer = properties['writer'];
  if (writer is! String ||
      !_writerId.hasMatch(writer) ||
      (expectedWriter != null && expectedWriter != writer)) {
    return null;
  }
  final encodedPage = properties['page'];
  final encodedTime = properties['updatedAt'];
  final page = encodedPage is String ? int.tryParse(encodedPage) : null;
  final time = encodedTime is String ? DateTime.tryParse(encodedTime) : null;
  // Reject normalized dates, non-UTC values, and non-decimal page strings.
  final progress = page != null &&
          page >= 0 &&
          page.toString() == encodedPage &&
          time != null &&
          time.isUtc &&
          time.toIso8601String() == encodedTime
      ? MokuroReadingProgress(page: page, updatedAt: time, writer: writer)
      : null;
  // A corrupt record can still be repaired if its volume and writer are valid.
  return (id: id, writer: writer, progress: progress);
}

int _compare(_Record a, _Record b) {
  final aTime = a.progress?.updatedAt;
  final bTime = b.progress?.updatedAt;
  if (aTime != null && bTime != null) {
    final byTime = aTime.compareTo(bTime);
    if (byTime != 0) return byTime;
  } else if (aTime != bTime) {
    return aTime == null ? -1 : 1;
  }
  final byWriter = a.writer.compareTo(b.writer);
  return byWriter != 0 ? byWriter : a.id.compareTo(b.id);
}

Map<String, dynamic> _decodeListing(http.Response response) {
  try {
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is Map<String, dynamic>) return decoded;
  } on FormatException {
    // Do not include response contents in the error.
  }
  throw const FormatException('Invalid Drive progress listing.');
}

Future<http.Response> _send(
  http.Client client,
  String token,
  String method,
  String path,
  Map<String, String> query, {
  Map<String, Object>? body,
  Duration timeout = _requestTimeout,
}) async {
  final uri = Uri.https(_host, path, query);
  final request = http.Request(method, uri)
    ..followRedirects = false
    ..headers['Authorization'] = 'Bearer $token';
  if (body != null) {
    request.headers['Content-Type'] = 'application/json';
    request.bodyBytes = utf8.encode(jsonEncode(body));
  }
  final response = await client
      .send(request)
      .then(http.Response.fromStream)
      .timeout(timeout);
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw http.ClientException(
      'Drive progress request failed with HTTP ${response.statusCode}.',
    );
  }
  return response;
}

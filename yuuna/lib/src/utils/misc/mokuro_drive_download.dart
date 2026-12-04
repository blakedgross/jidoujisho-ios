import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:html/parser.dart' as html;

const _driveHost = 'drive.google.com';
const _contentHost = 'drive.usercontent.google.com';
const _maxRedirects = 5;
const _maxArchiveBytes = 1024 * 1024 * 1024;
const _maxInterstitialBytes = 64 * 1024;
const _idleTimeout = Duration(seconds: 30);
const _downloadTimeout = Duration(minutes: 20);
final _driveToken = RegExp(r'^[A-Za-z0-9_-]{1,256}$');
final _driveCdnHost = RegExp(r'^doc-[a-z0-9-]+-docs\.googleusercontent\.com$');

/// Converts a Google Drive file share link to its direct download URL.
Uri mokuroDriveDownloadUri(String shareLink) {
  final uri = Uri.tryParse(shareLink.trim());
  if (uri == null || !_isSecureDriveUri(uri) || uri.host != _driveHost) {
    throw const FormatException('Enter an HTTPS Google Drive file share link.');
  }

  final List<String> segments;
  try {
    segments = uri.pathSegments;
  } on FormatException {
    throw const FormatException('Enter a valid Google Drive ZIP file link.');
  } on ArgumentError {
    throw const FormatException('Enter a valid Google Drive ZIP file link.');
  }
  if (segments.contains('folders') || uri.path == '/folderview') {
    throw const FormatException(
      'Drive folders cannot be imported. Share a ZIP file instead.',
    );
  }

  final String? id;
  if (segments.length >= 3 &&
      segments.length <= 4 &&
      segments[0] == 'file' &&
      segments[1] == 'd' &&
      (segments.length == 3 ||
          const {'', 'view', 'edit', 'preview'}.contains(segments[3]))) {
    id = segments[2];
  } else if (uri.path == '/open' || uri.path == '/uc') {
    id = _singleQueryValue(uri, 'id');
  } else {
    id = null;
  }
  if (id == null || !_driveToken.hasMatch(id)) {
    throw const FormatException('Enter a valid Google Drive ZIP file link.');
  }

  return _downloadUri(id, _resourceKey(uri));
}

Uri _downloadUri(String id, String? resourceKey) =>
    Uri.https(_contentHost, '/download', {
      'id': id,
      'export': 'download',
      if (resourceKey != null) 'resourcekey': resourceKey,
    });

String? _resourceKey(Uri uri) {
  final resourceKey = _singleQueryValue(uri, 'resourcekey');
  if (resourceKey != null && !_driveToken.hasMatch(resourceKey)) {
    throw const FormatException('The Google Drive link has an invalid resource key.');
  }
  return resourceKey;
}

/// Streams a Drive ZIP into [output]. The caller owns the staging file and
/// must clean it up if the download fails.
Future<void> downloadMokuroDriveArchive(
  Uri uri,
  File output, {
  void Function(int received, int? total)? onProgress,
  void Function(void Function())? registerCancel,
}) async {
  final id = _singleQueryValue(uri, 'id');
  if (!_isSecureDriveUri(uri) ||
      uri.host != _contentHost ||
      uri.path != '/download' ||
      id == null ||
      !_driveToken.hasMatch(id)) {
    throw const FormatException('Enter a valid Google Drive ZIP file link.');
  }
  final resourceKey = _resourceKey(uri);
  final client = HttpClient()..connectionTimeout = _idleTimeout;
  var expired = false;
  var active = true;
  var cancelled = false;
  const cancellation = FormatException('The Google Drive download was cancelled.');
  void checkCancelled() {
    if (cancelled) throw cancellation;
  }

  final deadline = Timer(_downloadTimeout, () {
    expired = true;
    client.close(force: true);
  });
  try {
    registerCancel?.call(() {
      if (!active || cancelled) return;
      cancelled = true;
      client.close(force: true);
    });
    checkCancelled();
    onProgress?.call(0, null);
    var next = _downloadUri(id, resourceKey);
    var redirects = 0;
    var confirmed = false;
    while (true) {
      checkCancelled();
      final request = await client.getUrl(next).timeout(_idleTimeout);
      // Validate every hop ourselves. Never send authentication or replay
      // cookies from any response, including the confirmation page.
      request.followRedirects = false;
      final response = await request.close().timeout(_idleTimeout);
      final status = response.statusCode;
      if (const {301, 302, 303, 307, 308}.contains(status)) {
        if (++redirects > _maxRedirects) {
          throw const FormatException('Google Drive redirected too many times.');
        }
        final locations = response.headers[HttpHeaders.locationHeader];
        final location = locations != null &&
                locations.length == 1 &&
                locations.single.isNotEmpty
            ? Uri.tryParse(locations.single)
            : null;
        if (location == null) {
          throw const FormatException('Google Drive returned an invalid redirect.');
        }
        final target = next.resolveUri(location);
        if (target.host == 'accounts.google.com') {
          throw const FormatException(
            'This Drive file requires sign-in. Use the system file picker or share the ZIP with anyone who has the link.',
          );
        }
        if (!_isSecureDriveUri(target)) {
          throw const FormatException('Google Drive redirected to an unsupported download site.');
        }
        await response.listen(null).cancel();
        next = target;
        continue;
      }
      if (status == HttpStatus.unauthorized ||
          status == HttpStatus.forbidden ||
          status == HttpStatus.notFound) {
        throw const FormatException(
          'Google Drive could not share this file. Check its sharing permissions and download quota, or use the system file picker.',
        );
      }
      if (status == HttpStatus.tooManyRequests) {
        throw const FormatException('Google Drive has limited downloads. Try again later.');
      }
      if (status != HttpStatus.ok) {
        throw FormatException('Google Drive download failed (HTTP $status).');
      }

      final mimeType = response.headers.contentType?.mimeType;
      if (mimeType == 'text/html' || mimeType == 'application/xhtml+xml') {
        if (confirmed || (next.host != _driveHost && next.host != _contentHost)) {
          throw const FormatException(_unavailable);
        }
        next = await _confirmationUri(response, id, resourceKey);
        confirmed = true;
        continue;
      }
      await _writeZip(response, output, onProgress, checkCancelled);
      checkCancelled();
      if (expired) {
        throw TimeoutException('Google Drive download expired.');
      }
      return;
    }
  } catch (error) {
    checkCancelled();
    if (expired || error is TimeoutException) {
      throw const FormatException('The Google Drive download timed out. Try again.');
    }
    if (error is SocketException) {
      throw const FormatException('Could not connect to Google Drive. Check your connection and try again.');
    }
    if (error is HttpException) {
      throw const FormatException('The Google Drive download was interrupted. Try again.');
    }
    rethrow;
  } finally {
    active = false;
    deadline.cancel();
    client.close(force: true);
  }
}

const _unavailable =
    'Google Drive did not provide a downloadable ZIP. Check sharing permissions and download quota, or use the system file picker.';
const _archiveTooLarge = 'The Google Drive ZIP exceeds the 1 GiB download limit.';

bool _isSecureDriveUri(Uri uri) =>
    uri.scheme == 'https' &&
    uri.authority == uri.host &&
    !uri.hasFragment &&
    (uri.host == _driveHost ||
        uri.host == _contentHost ||
        _driveCdnHost.hasMatch(uri.host));

String? _singleQueryValue(Uri uri, String name) {
  final List<String>? values;
  try {
    values = uri.queryParametersAll[name];
  } on FormatException {
    throw const FormatException('The Google Drive link has invalid parameters.');
  } on ArgumentError {
    throw const FormatException('The Google Drive link has invalid parameters.');
  }
  if (values == null) {
    return null;
  }
  if (values.length != 1) {
    throw const FormatException('The Google Drive link has ambiguous parameters.');
  }
  return values.single;
}

Future<Uri> _confirmationUri(
  HttpClientResponse response,
  String id,
  String? resourceKey,
) async {
  if (response.contentLength > _maxInterstitialBytes) {
    throw const FormatException(_unavailable);
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.timeout(_idleTimeout)) {
    if (bytes.length + chunk.length > _maxInterstitialBytes) {
      throw const FormatException(_unavailable);
    }
    bytes.add(chunk);
  }
  final document = html.parse(utf8.decode(bytes.takeBytes(), allowMalformed: true));
  final forms = document.querySelectorAll('form#download-form');
  if (forms.length != 1) {
    throw const FormatException(_unavailable);
  }
  final form = forms.single;
  if (form.attributes['action'] != 'https://$_contentHost/download' ||
      form.attributes['method']?.toLowerCase() != 'get') {
    throw const FormatException(_unavailable);
  }

  final parameters = <String, String>{};
  for (final input in form.querySelectorAll('input')) {
    final name = input.attributes['name'];
    if (name == null) {
      continue;
    }
    final value = input.attributes['value'];
    if (input.attributes['type']?.toLowerCase() != 'hidden' ||
        !const {'id', 'export', 'confirm', 'uuid', 'resourcekey'}.contains(name) ||
        value == null ||
        !_driveToken.hasMatch(value) ||
        parameters.containsKey(name)) {
      throw const FormatException(_unavailable);
    }
    parameters[name] = value;
  }
  if (parameters['id'] != id ||
      parameters['export'] != 'download' ||
      !parameters.containsKey('confirm') ||
      (parameters.containsKey('resourcekey') &&
          parameters['resourcekey'] != resourceKey)) {
    throw const FormatException(_unavailable);
  }
  if (resourceKey != null) {
    parameters['resourcekey'] = resourceKey;
  }
  return Uri.https(_contentHost, '/download', parameters);
}

Future<void> _writeZip(
  HttpClientResponse response,
  File output,
  void Function(int, int?)? onProgress,
  void Function() checkCancelled,
) async {
  final length = response.contentLength;
  final total = length >= 0 &&
          response.compressionState != HttpClientResponseCompressionState.decompressed
      ? length
      : null;
  if (total != null && total > _maxArchiveBytes) {
    throw const FormatException(_archiveTooLarge);
  }
  const localFileHeader = [0x50, 0x4b, 0x03, 0x04];
  const emptyArchiveHeader = [0x50, 0x4b, 0x05, 0x06];
  var size = 0;
  var prefixLength = 0;
  var matchesLocal = true;
  var matchesEmpty = true;
  RandomAccessFile? file;
  try {
    if (total != null) onProgress?.call(0, total);
    checkCancelled();
    await for (final chunk in response.timeout(_idleTimeout)) {
      checkCancelled();
      size += chunk.length;
      if (size > _maxArchiveBytes) {
        throw const FormatException(_archiveTooLarge);
      }
      if (total != null && size > total) {
        throw const HttpException('Unexpected Google Drive response length.');
      }
      var chunkOffset = 0;
      if (prefixLength < localFileHeader.length) {
        while (prefixLength < localFileHeader.length && chunkOffset < chunk.length) {
          final byte = chunk[chunkOffset++];
          matchesLocal = matchesLocal && byte == localFileHeader[prefixLength];
          matchesEmpty = matchesEmpty && byte == emptyArchiveHeader[prefixLength];
          if (!matchesLocal && !matchesEmpty) {
            throw const FormatException(_unavailable);
          }
          prefixLength++;
        }
        if (prefixLength < localFileHeader.length) {
          if (chunk.isNotEmpty) onProgress?.call(size, total);
          continue;
        }
        file = await output.open(mode: FileMode.write);
        await file.writeFrom(matchesLocal ? localFileHeader : emptyArchiveHeader);
      }
      if (chunkOffset < chunk.length) {
        await file!.writeFrom(chunk, chunkOffset);
      }
      checkCancelled();
      if (chunk.isNotEmpty) onProgress?.call(size, total);
    }
    if (file == null) {
      throw const FormatException(_unavailable);
    }
    if (total != null && size != total) {
      throw const HttpException('Unexpected Google Drive response length.');
    }
  } finally {
    await file?.close();
  }
}

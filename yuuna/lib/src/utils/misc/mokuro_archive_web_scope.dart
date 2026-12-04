import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path/path.dart' as path;

/// Keeps HTML imported from a ZIP inside its own offline reader scope.
class MokuroArchiveWebScope {
  MokuroArchiveWebScope._(this._root, this._volume);

  final String _root;
  final Uri _volume;

  /// Finds the published archive enclosing a Mokuro HTML file, if any.
  static MokuroArchiveWebScope? forVolume(Uri volume, Directory documents) {
    final file = _localPath(volume);
    if (file == null) {
      return null;
    }
    final mokuro = path.join(documents.path, 'Mokuro');
    if (!path.isWithin(mokuro, file)) {
      return null;
    }
    final parts = path.split(path.relative(file, from: mokuro));
    if (parts.length < 2 || !parts.first.startsWith('ZIP-')) {
      return null;
    }
    return MokuroArchiveWebScope._(path.join(mokuro, parts.first), volume);
  }

  /// Limits the reader to its local assets and prevents network loads.
  void configure(InAppWebViewSettings settings) {
    settings.allowingReadAccessTo = WebUri(Uri.directory(_root).toString());
    settings.allowFileAccessFromFileURLs = false;
    settings.allowUniversalAccessFromFileURLs = false;
    settings.allowContentAccess = false;
    settings.blockNetworkLoads = true;
    if (Platform.isIOS) {
      // WebKit content filters do not support regex alternation. If a rule
      // fails to compile, the iOS plugin does not load the initial page.
      settings.contentBlockers = [
        for (final scheme in ['^https?://', '^wss?://'])
          ContentBlocker(
            trigger: ContentBlockerTrigger(urlFilter: scheme),
            action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
          ),
      ];
    }
  }

  /// Allows same-document fragment navigation, not other HTML or deep links.
  Future<NavigationActionPolicy> navigationPolicy(
      InAppWebViewController _, NavigationAction action) async {
    return action.isForMainFrame &&
            action.request.url?.removeFragment() == _volume.removeFragment()
        ? NavigationActionPolicy.ALLOW
        : NavigationActionPolicy.CANCEL;
  }

  /// Resolves an image without passing out-of-scope paths to native readers.
  Uri? resolveImage(String reference) {
    final relative = Uri.tryParse(reference);
    if (relative == null ||
        relative.hasScheme ||
        relative.hasAuthority ||
        relative.hasAbsolutePath ||
        relative.hasQuery ||
        relative.hasFragment) {
      return null;
    }
    final uri = _volume.resolveUri(relative);
    final file = _localPath(uri);
    return file != null && path.isWithin(_root, file) ? uri : null;
  }

  static String? _localPath(Uri uri) {
    if (uri.scheme != 'file' || uri.host.isNotEmpty || uri.hasQuery) {
      return null;
    }
    try {
      return path.normalize(uri.removeFragment().toFilePath());
    } on UnsupportedError {
      return null;
    } on ArgumentError {
      return null;
    } on FormatException {
      return null;
    }
  }
}

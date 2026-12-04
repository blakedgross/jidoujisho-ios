import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';

const _progressScopes = ['https://www.googleapis.com/auth/drive.appdata'];
const _importScopes = ['https://www.googleapis.com/auth/drive.readonly'];
const _androidServerClientId =
    String.fromEnvironment('MOKURO_DRIVE_ANDROID_SERVER_CLIENT_ID');
const _iosConfiguration =
    MethodChannel('app.arianneorpilla.yuuna/mokuro_drive_configuration');
final _googleClientId = RegExp(r'^[0-9]+-[a-z0-9_-]+\.apps\.googleusercontent\.com$');

class MokuroDriveAccount {
  MokuroDriveAccount._();

  static final instance = MokuroDriveAccount._();

  final _signIn = GoogleSignIn.instance;
  Future<void> _nativeWork = Future<void>.value();
  Future<bool>? _initialization;
  bool _invalidConfiguration = false;
  bool _attemptedRestore = false;
  int _generation = 0;
  MokuroDriveSession? _session;
  String? _iosClientId;

  /// Reads the iOS registration from the app bundle before showing settings.
  Future<void> prepareConfiguration() async {
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      _iosClientId = await _optionalGoogleCall(
        () => _iosConfiguration.invokeMethod<String>('clientId'),
      );
    }
  }

  bool get isConfigured {
    if (kIsWeb || _invalidConfiguration) return false;
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => _googleClientId.hasMatch(_androidServerClientId),
      TargetPlatform.iOS => _googleClientId.hasMatch(_iosClientId ?? ''),
      _ => false,
    };
  }

  /// Restores identity once per process without asking for new Drive consent.
  /// The token accessors check their own scopes separately. On Android the
  /// credential provider can show a small account picker during restore.
  Future<MokuroDriveSession?> restore() {
    final generation = _generation;
    return _serialize(() async {
      if (generation != _generation) return null;
      if (_session != null || _attemptedRestore) return _session;
      _attemptedRestore = true;
      if (!await _ensureInitialized() || generation != _generation) return null;
      return _optionalGoogleCall(() async {
        final account = await _signIn.attemptLightweightAuthentication();
        if (account == null || generation != _generation) return null;
        return _session = MokuroDriveSession._(account);
      });
    });
  }

  /// Call only from the reading-progress settings; this may prompt for consent
  /// to access the app's private bookmark data.
  Future<MokuroDriveSession?> connect() => _connect(_progressScopes);

  /// Call only when the user opens the Drive picker. This may prompt for
  /// read-only Drive consent and does not enable reading-progress sync.
  Future<MokuroDriveSession?> connectForImport() => _connect(_importScopes);

  Future<MokuroDriveSession?> _connect(List<String> scopes) {
    final generation = _generation;
    return _serialize(() async {
      if (generation != _generation) return null;
      if (!await _ensureInitialized()) {
        throw StateError('Google Drive sign-in is not configured.');
      }
      if (generation != _generation) return null;
      try {
        var session = _session;
        if (session == null) {
          final account = await _signIn.authenticate(scopeHint: scopes);
          if (generation != _generation) return null;
          session = _session = MokuroDriveSession._(account);
        }
        final client = session._account.authorizationClient;
        var authorization = await client.authorizationForScopes(scopes);
        if (generation != _generation) return null;
        if (authorization == null) {
          await client.authorizeScopes(scopes);
          if (generation != _generation) return null;
          // Check the requested scope was actually granted, not just that the
          // SDK returned an access token after the consent flow.
          authorization = await client.authorizationForScopes(scopes);
          if (generation != _generation) return null;
        }
        if (authorization == null || authorization.accessToken.isEmpty) {
          throw StateError('Google Drive did not grant the requested access.');
        }
        return session;
      } on GoogleSignInException catch (error) {
        if (error.code == GoogleSignInExceptionCode.canceled) return null;
        rethrow;
      }
    });
  }

  /// Invalidates both kinds of access locally without deleting synced data,
  /// removing offline imports, or revoking Google Drive consent.
  Future<void> disconnect() {
    // Invalidate outstanding sessions immediately, including token requests
    // already running in the SDK. The sign-out itself is serialized below.
    _generation++;
    _attemptedRestore = true;
    _session = null;
    return _serialize(() async {
      if (await _ensureInitialized()) await _signIn.signOut();
    });
  }

  Future<String?> _accessToken(
    MokuroDriveSession session,
    List<String> scopes,
  ) {
    return _serialize(() async {
      if (!identical(_session, session)) return null;
      return _optionalGoogleCall(() async {
        final authorization = await session._account.authorizationClient
            .authorizationForScopes(scopes);
        final token = authorization?.accessToken;
        if (!identical(_session, session) || token == null || token.isEmpty) {
          return null;
        }
        return token;
      });
    });
  }

  Future<bool> _ensureInitialized() async {
    if (!isConfigured) return false;
    return _initialization ??= _initialize();
  }

  Future<bool> _initialize() async {
    final initialized = await _optionalGoogleCall(() async {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        // Use the same registration the OS uses for the OAuth callback.
        // No separate Flutter build flag is needed.
        await _signIn.initialize(clientId: _iosClientId);
      } else {
        await _signIn.initialize(serverClientId: _androidServerClientId);
      }
      return true;
    });
    _invalidConfiguration = initialized != true;
    return !_invalidConfiguration;
  }

  // The native SDK expects its operations to run to completion one at a time.
  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _nativeWork.then((_) => action());
    _nativeWork = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<T?> _optionalGoogleCall<T>(Future<T?> Function() action) async {
    try {
      return await action();
    } on GoogleSignInException {
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}

class MokuroDriveSession {
  MokuroDriveSession._(this._account);

  final GoogleSignInAccount _account;

  String get accountId => _account.id;
  String get email => _account.email;

  /// Gets an app-data token for progress sync without prompting for consent.
  Future<String?> accessToken() =>
      MokuroDriveAccount.instance._accessToken(this, _progressScopes);

  /// Gets a read-only Drive token for the picker without prompting for consent.
  Future<String?> importAccessToken() =>
      MokuroDriveAccount.instance._accessToken(this, _importScopes);
}

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:cryptography/cryptography.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';
import 'models.dart';
import 'version.dart';
import 'server_options.dart';
import 'secrets.dart';
import 'web/browser.dart';
import 'web/web_config.dart';

/// Pre-filled server address. `make app-run` points it at the shared LAN test server via
/// --dart-define=LINKORY_DEFAULT_SERVER; release builds leave it to the user.
const _configuredServer = String.fromEnvironment('LINKORY_DEFAULT_SERVER', defaultValue: 'http://127.0.0.1:8090');

/// The browser edition is served by the server itself, so it always talks to the origin that served it
/// (LINKORY_DEFAULT_SERVER overrides this for development against another server).
String get defaultServer => kIsWeb && !const bool.hasEnvironment('LINKORY_DEFAULT_SERVER') ? browserOrigin() : _configuredServer;

/// True when the server address is not the user's choice (browser edition, unless the serving server allows others).
bool get serverIsFixed => kIsWeb && !webCustomServerAllowed;

enum AuthStatus { loading, loggedOut, loggedIn }

class SessionState {
  SessionState({this.status = AuthStatus.loading, String? serverUrl, this.username = '', this.deviceId = ''}) : serverUrl = serverUrl ?? defaultServer;
  final AuthStatus status;
  final String serverUrl, username, deviceId;
  SessionState copyWith({AuthStatus? status, String? serverUrl, String? username, String? deviceId}) => SessionState(
        status: status ?? this.status,
        serverUrl: serverUrl ?? this.serverUrl,
        username: username ?? this.username,
        deviceId: deviceId ?? this.deviceId,
      );
}

final prefsProvider = Provider<SharedPreferences>((_) => throw UnimplementedError('override in main'));

final apiProvider = Provider<ApiClient>((ref) {
  // One client per app; its tokens are mutated by SessionController.
  final s = ref.read(sessionProvider);
  return ApiClient(
    baseUrl: s.serverUrl,
    onTokens: (t) => ref.read(sessionProvider.notifier)._saveTokens(t),
    onAuthLost: () => ref.read(sessionProvider.notifier)._authLost(),
  );
});

final sessionProvider = NotifierProvider<SessionController, SessionState>(SessionController.new);

/// Owns login state, persisted credentials and this device's identity key.
class SessionController extends Notifier<SessionState> {
  late SharedPreferences _p;
  late Secrets _sec;

  @override
  SessionState build() {
    _p = ref.read(prefsProvider);
    _sec = ref.read(secretsProvider);
    final refresh = _sec.get('refresh');
    final savedServer = _p.getString('device_server') ?? '';
    final serverMismatch = serverIsFixed && savedServer.isNotEmpty && !sameServerIdentity(savedServer, defaultServer);
    // The refresh token is what keeps you signed in; a missing/expired access token is simply renewed.
    final loggedIn = refresh != null && _p.getString('device_id') != null && !serverMismatch;
    return SessionState(
      status: loggedIn ? AuthStatus.loggedIn : AuthStatus.loggedOut,
      serverUrl: serverIsFixed ? defaultServer : (_p.getString('server_url') ?? defaultServer),
      username: serverMismatch ? '' : (_p.getString('username') ?? ''),
      deviceId: serverMismatch ? '' : (_p.getString('device_id') ?? ''),
    );
  }

  /// Called once after the providers are wired so the API client holds the persisted tokens.
  void restoreTokens(ApiClient api) {
    if (state.status != AuthStatus.loggedIn) return;
    final a = _sec.get('access'), r = _sec.get('refresh');
    if (r != null) api.tokens = Tokens(a ?? '', r);
  }

  Future<void> register(String server, String username, String password) async {
    final api = ref.read(apiProvider)..baseUrl = _norm(server);
    await api.request('POST', '/auth/register', body: {'username': username, 'password': password}, auth: false);
  }

  Future<void> login(String server, String username, String password) async {
    final api = ref.read(apiProvider)..baseUrl = _norm(server);
    final pub = await _publicKey();
    final j = await api.request('POST', '/auth/login', auth: false, body: {
      'username': username,
      'password': password,
      'device': {
        // Reuse the device identity only for the same server+account; otherwise register anew.
        if (sameServerIdentity(_p.getString('device_server') ?? '', api.baseUrl) && _p.getString('username') == username)
          'device_id': _p.getString('device_id'),
        'name': await deviceDisplayName(),
        'type': deviceTypeName(),
        'os_version': osVersionString(),
        'app_version': appVersion,
        'public_key': pub,
      },
    });
    api.tokens = Tokens(j['access_token'], j['refresh_token']);
    await _p.setString('server_url', api.baseUrl);
    await _p.setString('device_server', api.baseUrl);
    await _p.setString('username', username);
    await _p.setString('device_id', j['device_id']);
    await _saveTokens(api.tokens!);
    state = state.copyWith(
        status: AuthStatus.loggedIn, serverUrl: api.baseUrl, username: username, deviceId: j['device_id']);
  }

  /// Other devices are signed out by the server; this one keeps its session.
  Future<void> changePassword(String oldPw, String newPw) =>
      ref.read(apiProvider).request('POST', '/auth/password', body: {'old_password': oldPw, 'new_password': newPw});

  Future<void> logout() async {
    final api = ref.read(apiProvider);
    try {
      await api.request('POST', '/auth/logout');
    } catch (_) {}
    await _clearAuth();
  }

  void _authLost() {
    _clearAuth();
  }

  Future<void> _clearAuth() async {
    ref.read(apiProvider).tokens = null;
    state = state.copyWith(status: AuthStatus.loggedOut);
    await Future.wait([_sec.remove('access'), _sec.remove('refresh')]);
  }

  Future<void> _saveTokens(Tokens t) async {
    if (!identical(ref.read(apiProvider).tokens, t)) return;
    await Future.wait([_sec.set('access', t.access), _sec.set('refresh', t.refresh)]);
  }

  String _norm(String s) {
    s = s.trim();
    if (!s.contains('://')) s = 'http://$s';
    return s.endsWith('/') ? s.substring(0, s.length - 1) : s;
  }

  // The identity key never leaves the device; only the public half is registered.
  Future<String> _publicKey() async {
    final alg = Ed25519();
    var seedB64 = _sec.get('key_seed');
    final KeyPair pair;
    if (seedB64 == null) {
      pair = await alg.newKeyPair();
      final seed = await (pair as SimpleKeyPair).extractPrivateKeyBytes();
      await _sec.set('key_seed', base64Encode(seed));
    } else {
      pair = await alg.newKeyPairFromSeed(base64Decode(seedB64));
    }
    final pub = await (pair as SimpleKeyPair).extractPublicKey();
    return base64Encode(pub.bytes);
  }
}

/// Platform identity helpers (also used to describe this device before sign-in).
String deviceTypeName() {
  if (kIsWeb) return 'web';
  return switch (defaultTargetPlatform) {
    TargetPlatform.macOS => 'macos',
    TargetPlatform.windows => 'windows',
    TargetPlatform.android => 'android',
    TargetPlatform.iOS => 'ios',
    _ => 'linux',
  };
}

Future<String> deviceDisplayName() async {
  if (kIsWeb) return browserLabel();
  try {
    // Phones report "localhost" as hostname; use the model name there.
    if (Platform.isAndroid) {
      final a = await DeviceInfoPlugin().androidInfo;
      final n = '${a.manufacturer} ${a.model}'.trim();
      if (n.isNotEmpty) return n.length > 60 ? n.substring(0, 60) : n;
    } else if (Platform.isIOS) {
      final i = await DeviceInfoPlugin().iosInfo;
      if (i.name.isNotEmpty) return i.name.length > 60 ? i.name.substring(0, 60) : i.name;
    }
    final h = Platform.localHostname;
    return h.length > 60 ? h.substring(0, 60) : h;
  } catch (_) {
    return deviceTypeName();
  }
}

String osVersionString() {
  if (kIsWeb) return '';
  try {
    final v = Platform.operatingSystemVersion;
    return v.length > 60 ? '${v.substring(0, 60)}…' : v;
  } catch (_) {
    return '';
  }
}

/// Theme preference: system / light / dark, persisted.
class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() {
    final v = ref.read(prefsProvider).getString('theme_mode');
    return ThemeMode.values.where((m) => m.name == v).firstOrNull ?? ThemeMode.system;
  }

  void set(ThemeMode m) {
    state = m;
    ref.read(prefsProvider).setString('theme_mode', m.name);
  }
}

final themeModeProvider = NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

/// True until the user signs in: the app is fully browsable but not connected to anything.
final isGuestProvider = Provider<bool>((ref) => ref.watch(sessionProvider.select((s) => s.status)) != AuthStatus.loggedIn);

/// This device as it would be registered, for showing in the device pages before sign-in.
final guestDeviceProvider = FutureProvider<Device>((ref) async => Device(
      id: 'local',
      name: await deviceDisplayName(),
      type: deviceTypeName(),
      osVersion: osVersionString(),
      appVersion: appVersion,
      status: 'offline',
      current: true,
    ));

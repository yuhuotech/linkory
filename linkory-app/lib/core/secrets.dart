import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef _SecureWrite = Future<void> Function(String key, String value);
typedef _SecureDelete = Future<void> Function(String key);

/// Credentials (tokens, device identity key).
///
/// Signing in must survive restarts, reinstalls and rebuilds. The OS keychain alone cannot promise
/// that: items are bound to the app's code signature on macOS (a rebuilt or re-signed app may no
/// longer read them) and the Linux secret service may be locked or absent. Every value is written
/// to the keychain (best effort) AND to the app's private preferences alongside a monotonic version
/// counter and deletion tombstone, so a stale keychain entry can never overwrite a newer rotated
/// refresh token or resurrect a signed-out session.
class Secrets {
  Secrets._(this._cache, this._versions, this._write, this._delete, this._prefs);

  /// In-memory only (tests).
  factory Secrets.memory([Map<String, String> initial = const {}]) =>
      Secrets._({...initial}, {}, null, null, null);

  static const keys = ['access', 'refresh', 'key_seed'];

  final Map<String, String> _cache;
  final Map<String, int> _versions;
  final Map<String, Future<void>> _chains = {};
  final _SecureWrite? _write;
  final _SecureDelete? _delete;
  final SharedPreferences? _prefs;

  static String _pk(String k) => 'secret_$k';
  static String _pv(String k) => 'secret_v_$k';
  static String _pd(String k) => 'secret_del_$k';
  static String _kv(String k) => '${k}__v';

  static Future<Secrets> load(SharedPreferences prefs) {
    const store = FlutterSecureStorage();
    return loadWithAdapter(
      prefs,
      read: (k) => store.read(key: k),
      write: (k, v) => store.write(key: k, value: v),
      delete: (k) => store.delete(key: k),
    );
  }

  @visibleForTesting
  static Future<Secrets> loadWithAdapter(
    SharedPreferences prefs, {
    required Future<String?> Function(String key) read,
    required Future<void> Function(String key, String value) write,
    required Future<void> Function(String key) delete,
  }) async {
    final s = Secrets._({}, {}, write, delete, prefs);
    var secureAvail = true;
    for (final k in keys) {
      String? kv;
      var kVer = 0;
      if (secureAvail) {
        try {
          kv = await read(k);
          kVer = int.tryParse(await read(_kv(k)) ?? '') ?? 0;
        } catch (e) {
          secureAvail = false;
          debugPrint('secure storage unavailable, using preferences: $e');
        }
      }

      final pv = prefs.getString(_pk(k)) ?? prefs.getString(k);
      final pVer = prefs.getInt(_pv(k)) ?? 0;
      final pDel = prefs.getBool(_pd(k)) ?? false;

      // A newer deletion tombstone wins over a stale keychain copy left behind while locked.
      if (pDel && pVer >= kVer) {
        s._versions[k] = pVer;
        if (secureAvail && kv != null) {
          try {
            await delete(k);
            await delete(_kv(k));
          } catch (_) {}
        }
        continue;
      }

      String? winner;
      int winVer;
      if (kv != null && pv != null) {
        if (pVer > kVer) {
          winner = pv;
          winVer = pVer;
        } else {
          winner = kv;
          winVer = kVer;
        }
      } else if (kv != null) {
        winner = kv;
        winVer = kVer;
      } else if (pv != null) {
        winner = pv;
        winVer = pVer;
      } else {
        s._versions[k] = pVer > kVer ? pVer : kVer;
        continue;
      }

      s._cache[k] = winner;
      s._versions[k] = winVer;
      await prefs.setString(_pk(k), winner);
      await prefs.setInt(_pv(k), winVer);
      await prefs.remove(_pd(k));
      await prefs.remove(k);
      if (secureAvail && (kv != winner || kVer != winVer)) {
        try {
          await write(k, winner);
          await write(_kv(k), '$winVer');
        } catch (_) {
          secureAvail = false;
        }
      }
    }
    return s;
  }

  String? get(String key) => _cache[key];

  Future<void> _enqueue(String key, Future<void> Function() op) {
    final prev = _chains[key] ?? Future<void>.value();
    final next = prev.then((_) => op(), onError: (_) => op());
    _chains[key] = next;
    return next;
  }

  Future<void> set(String key, String value) {
    _cache[key] = value;
    final ver = (_versions[key] ?? 0) + 1;
    _versions[key] = ver;
    if (_write == null && _prefs == null) return Future<void>.value();
    return _enqueue(key, () async {
      await _prefs?.setString(_pk(key), value);
      await _prefs?.setInt(_pv(key), ver);
      await _prefs?.remove(_pd(key));
      if (_write != null) {
        try {
          await _write(key, value);
          await _write(_kv(key), '$ver');
        } catch (_) {}
      }
    });
  }

  Future<void> remove(String key) {
    _cache.remove(key);
    final ver = (_versions[key] ?? 0) + 1;
    _versions[key] = ver;
    if (_delete == null && _prefs == null) return Future<void>.value();
    return _enqueue(key, () async {
      await _prefs?.remove(_pk(key));
      await _prefs?.remove(key);
      await _prefs?.setInt(_pv(key), ver);
      await _prefs?.setBool(_pd(key), true);
      if (_delete != null) {
        try {
          await _delete(key);
          await _delete(_kv(key));
        } catch (_) {}
      }
    });
  }
}

final secretsProvider = Provider<Secrets>((_) => Secrets.memory());

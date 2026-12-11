import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:linkory_app/core/api.dart';
import 'package:linkory_app/core/models.dart';
import 'package:linkory_app/core/relay_transfer.dart';
import 'package:linkory_app/core/secrets.dart';
import 'package:shared_preferences/shared_preferences.dart';

String _makeJwt({required int expSeconds}) {
  String b64(Map<String, Object?> m) =>
      base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  return '${b64({'alg': 'HS256', 'typ': 'JWT'})}.${b64({'exp': expSeconds})}.sig';
}

void main() {
  group('ApiClient', () {
    test('in-flight refresh does not resurrect tokens after logout or account switch', () async {
      final refreshRelease = Completer<void>();
      var authLostCalls = 0;
      var savedCalls = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/auth/refresh') {
          await refreshRelease.future;
          return http.Response(
            jsonEncode({'access_token': 'old-refreshed-a', 'refresh_token': 'old-refreshed-r'}),
            200,
          );
        }
        return http.Response('{}', 200);
      });

      final api = ApiClient(
        baseUrl: 'http://127.0.0.1:8090',
        tokens: Tokens('a1', 'r1'),
        onTokens: (_) async => savedCalls++,
        onAuthLost: () => authLostCalls++,
        client: client,
      );

      final fut = api.refreshToken();
      // User logs out while refresh is in flight.
      api.tokens = null;
      refreshRelease.complete();

      expect(await fut, isFalse);
      expect(api.tokens, isNull);
      expect(savedCalls, 0);
      expect(authLostCalls, 0);
    });

    test('in-flight refresh 401 does not clear newly signed-in account tokens', () async {
      final refreshRelease = Completer<void>();
      var authLostCalls = 0;
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/auth/refresh') {
          await refreshRelease.future;
          return http.Response(jsonEncode({'code': 'unauthorized', 'message': 'expired'}), 401);
        }
        return http.Response('{}', 200);
      });

      final api = ApiClient(
        baseUrl: 'http://127.0.0.1:8090',
        tokens: Tokens('a1', 'r1'),
        onAuthLost: () => authLostCalls++,
        client: client,
      );

      final fut = api.refreshToken();
      final switched = Tokens('a2', 'r2');
      api.tokens = switched;
      refreshRelease.complete();

      expect(await fut, isFalse);
      expect(identical(api.tokens, switched), isTrue);
      expect(authLostCalls, 0);
    });

    test('non-Map JSON error responses become ApiException instead of TypeError', () async {
      final client = MockClient((_) async => http.Response('"gateway error"', 502));
      final api = ApiClient(baseUrl: 'http://127.0.0.1:8090', client: client);
      await expectLater(
        api.request('GET', '/devices', auth: false),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 502)),
      );
    });

    test('ensureFreshToken refreshes near-expiry JWT proactively', () async {
      var refreshCalls = 0;
      final freshJwt = _makeJwt(expSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 900);
      final expiredJwt = _makeJwt(expSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000 - 10);
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/auth/refresh') {
          refreshCalls++;
          return http.Response(jsonEncode({'access_token': freshJwt, 'refresh_token': 'r2'}), 200);
        }
        return http.Response('{}', 200);
      });
      final api = ApiClient(baseUrl: 'http://127.0.0.1:8090', tokens: Tokens(expiredJwt, 'r1'), client: client);

      expect(await api.ensureFreshToken(), isTrue);
      expect(refreshCalls, 1);
      expect(api.tokens?.access, freshJwt);
      // Already fresh -> no second refresh needed.
      expect(await api.ensureFreshToken(), isTrue);
      expect(refreshCalls, 1);
    });
  });

  group('File name and task id safety', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('linkory_fname'));
    tearDown(() => tmp.delete(recursive: true));

    test('uniqueTarget blocks path traversal, control chars and Windows reserved names', () async {
      final f1 = await uniqueTarget(tmp, '../../evil.txt');
      expect(f1.parent.path, tmp.path);
      expect(f1.path.endsWith('${Platform.pathSeparator}evil.txt'), isTrue);

      final f2 = await uniqueTarget(tmp, r'..\..\Windows\System32\cmd.exe');
      expect(f2.parent.path, tmp.path);
      expect(f2.path.endsWith('${Platform.pathSeparator}cmd.exe'), isTrue);

      final f3 = await uniqueTarget(tmp, 'CON.txt');
      expect(f3.parent.path, tmp.path);
      expect(f3.path.split(Platform.pathSeparator).last.toUpperCase(), isNot('CON.TXT'));

      final f4 = await uniqueTarget(tmp, '..');
      expect(f4.parent.path, tmp.path);
      expect(f4.path.split(Platform.pathSeparator).last, isNot('..'));
    });

    test('isSafeTaskId rejects traversal and accepts normal IDs', () {
      expect(isSafeTaskId('0f8fad5b-d9cb-469f-a165-70867728950e'), isTrue);
      expect(isSafeTaskId('t_123'), isTrue);
      expect(isSafeTaskId('../escape'), isFalse);
      expect(isSafeTaskId('a/b'), isFalse);
      expect(isSafeTaskId(''), isFalse);
    });
  });

  group('Secrets versioned dual-store', () {
    test('newer prefs token is not overwritten by stale keychain value after keychain recovers', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final keychain = <String, String>{};
      var keychainFail = false;

      Future<String?> read(String k) async {
        if (keychainFail) throw Exception('keychain locked');
        return keychain[k];
      }

      Future<void> write(String k, String v) async {
        if (keychainFail) throw Exception('keychain locked');
        keychain[k] = v;
      }

      Future<void> delete(String k) async {
        if (keychainFail) throw Exception('keychain locked');
        keychain.remove(k);
      }

      final s1 = await Secrets.loadWithAdapter(prefs, read: read, write: write, delete: delete);
      await s1.set('refresh', 'tok-v1');
      expect(keychain['refresh'], 'tok-v1');

      // Keychain locks temporarily while refresh token rotates to tok-v2.
      keychainFail = true;
      await s1.set('refresh', 'tok-v2');

      // Next app launch: keychain is unlocked again, still holding stale tok-v1.
      keychainFail = false;
      final s2 = await Secrets.loadWithAdapter(prefs, read: read, write: write, delete: delete);
      expect(s2.get('refresh'), 'tok-v2');
      expect(keychain['refresh'], 'tok-v2');
    });

    test('logout deletion tombstone prevents stale keychain token from resurrecting session', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final keychain = <String, String>{};
      var keychainFail = false;

      Future<String?> read(String k) async {
        if (keychainFail) throw Exception('keychain locked');
        return keychain[k];
      }

      Future<void> write(String k, String v) async {
        if (keychainFail) throw Exception('keychain locked');
        keychain[k] = v;
      }

      Future<void> delete(String k) async {
        if (keychainFail) throw Exception('keychain locked');
        keychain.remove(k);
      }

      final s1 = await Secrets.loadWithAdapter(prefs, read: read, write: write, delete: delete);
      await s1.set('refresh', 'tok-v1');

      // Keychain fails during logout delete.
      keychainFail = true;
      await s1.remove('refresh');

      // Next launch with keychain recovered must stay logged out.
      keychainFail = false;
      final s2 = await Secrets.loadWithAdapter(prefs, read: read, write: write, delete: delete);
      expect(s2.get('refresh'), isNull);
      expect(keychain.containsKey('refresh'), isFalse);
    });

    test('unawaited remove followed immediately by set does not erase the new token', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final keychain = <String, String>{};
      final slowDelete = Completer<void>();

      final s = await Secrets.loadWithAdapter(
        prefs,
        read: (k) async => keychain[k],
        write: (k, v) async => keychain[k] = v,
        delete: (k) async {
          await slowDelete.future;
          keychain.remove(k);
        },
      );
      await s.set('refresh', 'old');

      final rem = s.remove('refresh');
      final set = s.set('refresh', 'new');
      slowDelete.complete();
      await Future.wait([rem, set]);

      expect(s.get('refresh'), 'new');
      expect(keychain['refresh'], 'new');
    });
  });

  group('relayUpload robustness', () {
    late Directory tmp;
    setUp(() async => tmp = await Directory.systemTemp.createTemp('linkory_relay_up'));
    tearDown(() => tmp.delete(recursive: true));

    test('returns fileError immediately when source file is missing', () async {
      final api = ApiClient(baseUrl: 'http://127.0.0.1:1', tokens: Tokens('tok', 'ref'));
      final task = Transfer(
        id: 't-missing',
        sender: 'mac',
        receiver: 'win',
        fileName: 'gone.bin',
        size: 100,
        status: 'ACCEPTED',
        createdAt: DateTime.now(),
        sha256: '0' * 64,
      );
      final status = await relayUpload(api, task, '${tmp.path}/does_not_exist.bin', (_) {});
      expect(status, RelayUploadStatus.fileError);
    });

    test('large upload recovers when server rejects with 401 before draining request body', () async {
      final data = List<int>.generate(2 * 1024 * 1024, (i) => (i * 17) & 0xff);
      final sum = sha256.convert(data).toString();
      final src = File('${tmp.path}/big.bin')..writeAsBytesSync(data);
      var attempts = 0;
      var receivedBytes = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((req) async {
        if (req.method == 'POST' && req.uri.path == '/api/v1/auth/refresh') {
          await utf8.decoder.bind(req).join();
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'access_token': 'fresh-big', 'refresh_token': 'ref2'}));
          await req.response.close();
          return;
        }
        if (req.method == 'PUT' && req.uri.path == '/api/v1/transfers/t-big/data') {
          attempts++;
          if (req.headers.value('authorization') != 'Bearer fresh-big') {
            // Immediately respond 401 and close without draining the 2 MiB body (real server behavior).
            req.response.statusCode = 401;
            await req.response.close();
            return;
          }
          await for (final ch in req) {
            receivedBytes += ch.length;
          }
          req.response.statusCode = 200;
          await req.response.close();
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final api = ApiClient(baseUrl: 'http://127.0.0.1:${server.port}', tokens: Tokens('stale', 'ref1'));
      final task = Transfer(
        id: 't-big',
        sender: 'mac',
        receiver: 'win',
        fileName: 'big.bin',
        size: data.length,
        status: 'ACCEPTED',
        createdAt: DateTime.now(),
        sha256: sum,
      );

      final status = await relayUpload(api, task, src.path, (_) {});
      expect(status, RelayUploadStatus.ok);
      expect(attempts, 2);
      expect(receivedBytes, data.length);
    });

    test('large upload recovers immediately when raw TCP server writes 401 and destroys socket without reading body', () async {
      // Simulates Go net/http middleware returning 401 without draining a multi-MB PUT body.
      final data = List<int>.generate(4 * 1024 * 1024, (i) => (i * 29) & 0xff);
      final sum = sha256.convert(data).toString();
      final src = File('${tmp.path}/big_raw.bin')..writeAsBytesSync(data);
      var putAttempts = 0;
      var receivedBytes = 0;

      final rawServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(rawServer.close);
      rawServer.listen((sock) async {
        try {
          final headerBytes = <int>[];
          var headerEnd = -1;
          var contentLength = 0;
          var method = '';
          var path = '';
          var auth = '';
          var bodyRead = 0;
          await for (final chunk in sock) {
            if (headerEnd < 0) {
              headerBytes.addAll(chunk);
              final text = latin1.decode(headerBytes);
              final idx = text.indexOf('\r\n\r\n');
              if (idx < 0) continue;
              headerEnd = idx + 4;
              final lines = text.substring(0, idx).split('\r\n');
              final parts = lines.first.split(' ');
              method = parts[0];
              path = parts[1];
              for (final line in lines.skip(1)) {
                final lower = line.toLowerCase();
                if (lower.startsWith('authorization:')) auth = line.substring(14).trim();
                if (lower.startsWith('content-length:')) contentLength = int.tryParse(line.substring(15).trim()) ?? 0;
              }
              bodyRead = headerBytes.length - headerEnd;
              if (method == 'PUT' && path == '/api/v1/transfers/t-raw401/data') {
                putAttempts++;
                if (auth != 'Bearer fresh-raw') {
                  sock.write('HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');
                  await sock.flush();
                  sock.destroy(); // close immediately without draining the 4 MiB body
                  return;
                }
              }
            } else {
              bodyRead += chunk.length;
            }
            if (bodyRead >= contentLength) break;
          }
          if (method == 'POST' && path == '/api/v1/auth/refresh') {
            final body = jsonEncode({'access_token': 'fresh-raw', 'refresh_token': 'ref2'});
            sock.write('HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n$body');
            await sock.flush();
            await sock.close();
          } else if (method == 'PUT' && path == '/api/v1/transfers/t-raw401/data') {
            receivedBytes = bodyRead;
            sock.write('HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');
            await sock.flush();
            await sock.close();
          }
        } catch (_) {
          sock.destroy();
        }
      });

      final api = ApiClient(baseUrl: 'http://127.0.0.1:${rawServer.port}', tokens: Tokens('stale-raw', 'ref1'));
      final task = Transfer(
        id: 't-raw401',
        sender: 'mac',
        receiver: 'win',
        fileName: 'big_raw.bin',
        size: data.length,
        status: 'ACCEPTED',
        createdAt: DateTime.now(),
        sha256: sum,
      );

      final status = await relayUpload(api, task, src.path, (_) {});
      expect(status, RelayUploadStatus.ok);
      expect(putAttempts, 2);
      expect(receivedBytes, data.length);
    });
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkory_app/core/api.dart';
import 'package:linkory_app/core/models.dart';
import 'package:linkory_app/core/relay_transfer.dart';
import 'package:linkory_app/core/secrets.dart';
import 'package:linkory_app/core/session.dart';
import 'package:linkory_app/core/store.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> until(bool Function() ok, {String what = 'condition', Duration timeout = const Duration(seconds: 8)}) async {
  final end = DateTime.now().add(timeout);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) fail('timeout waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('linkory_tr_recovery'));
  tearDown(() => tmp.delete(recursive: true));

  Map<String, dynamic> taskJson({
    required String id,
    required String sender,
    required String receiver,
    required String name,
    required int size,
    required String sum,
    required String status,
  }) =>
      {
        'id': id,
        'sender_device_id': sender,
        'receiver_device_id': receiver,
        'file_name': name,
        'size': size,
        'sha256': sum,
        'status': status,
        'mode': 'relay',
        'error': '',
        'created_at': '2026-10-09T10:00:00Z',
        'updated_at': '2026-10-09T10:00:00Z',
      };

  test('sendFile still uploads when transfer.accept arrives before POST /transfers returns', () async {
    final payload = utf8.encode('ANG first-transfer race regression payload');
    final sum = sha256.convert(payload).toString();
    final src = File('${tmp.path}/report.docx')..writeAsBytesSync(payload);
    final uploaded = Completer<List<int>>();
    late AppStore store;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'POST' && path == '/api/v1/transfers') {
        await utf8.decoder.bind(req).join();
        final accepted = taskJson(id: 't-race', sender: 'mac', receiver: 'win', name: 'report.docx', size: payload.length, sum: sum, status: 'ACCEPTED');
        // Receiver auto-accepted and WS transfer.accept beat the HTTP 201 response back to the sender.
        store.debugEvent('transfer.accept', accepted);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        req.response
          ..statusCode = 201
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-race', sender: 'mac', receiver: 'win', name: 'report.docx', size: payload.length, sum: sum, status: 'WAITING_ACCEPT')));
        await req.response.close();
        return;
      }
      if (req.method == 'PUT' && path == '/api/v1/transfers/t-race/data') {
        final bytes = <int>[];
        await for (final ch in req) {
          bytes.addAll(ch);
        }
        if (!uploaded.isCompleted) uploaded.complete(bytes);
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'status': 'VERIFYING', 'bytes': bytes.length}));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'mac',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
      'transfer_mode': 'relay',
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    store = c.read(storeProvider.notifier);

    await store.sendFile('win', src.path);

    // State must NOT regress to WAITING_ACCEPT ("等待对方确认").
    expect(c.read(storeProvider).transfers.single.status, 'ACCEPTED');
    final got = await uploaded.future.timeout(const Duration(seconds: 5));
    expect(got, payload);
  });

  test('loadTransfers auto-accepts missed offers and retries transient POST /accept failures', () async {
    final payload = utf8.encode('missed offer recovered after reconnect');
    final sum = sha256.convert(payload).toString();
    final saveDir = Directory('${tmp.path}/recv');
    var acceptCalls = 0;
    var completed = false;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'GET' && path == '/api/v1/transfers') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'transfers': [
              taskJson(id: 't-miss', sender: 'mac', receiver: 'win', name: 'handbook.docx', size: payload.length, sum: sum, status: 'WAITING_ACCEPT'),
            ],
          }));
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/api/v1/transfers/t-miss/accept') {
        acceptCalls++;
        if (acceptCalls == 1) {
          req.response
            ..statusCode = 503
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'code': 'unavailable', 'message': 'transient'}));
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-miss', sender: 'mac', receiver: 'win', name: 'handbook.docx', size: payload.length, sum: sum, status: 'ACCEPTED')));
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && path == '/api/v1/transfers/t-miss/data') {
        req.response
          ..statusCode = 200
          ..headers.contentLength = payload.length
          ..add(payload);
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/api/v1/transfers/t-miss/complete') {
        completed = true;
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-miss', sender: 'mac', receiver: 'win', name: 'handbook.docx', size: payload.length, sum: sum, status: 'COMPLETED')));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'win',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': saveDir.path,
      'auto_accept': true,
      'transfer_mode': 'relay',
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));

    await c.read(storeProvider.notifier).loadTransfers();
    await until(() => completed, what: 'auto-accept retry and download complete');

    expect(acceptCalls, 2);
    expect(File('${saveDir.path}/handbook.docx').readAsBytesSync(), payload);
  });

  test('relayUpload and relayDownload refresh expired tokens on 401 and retry 408 peer_timeout', () async {
    final payload = utf8.encode('relay auth refresh and peer_timeout retry');
    final sum = sha256.convert(payload).toString();
    final src = File('${tmp.path}/src.bin')..writeAsBytesSync(payload);
    final saveDir = Directory('${tmp.path}/out');
    var refreshCalls = 0;
    var putAttempts = 0;
    var getAttempts = 0;
    List<int>? uploaded;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'POST' && path == '/api/v1/auth/refresh') {
        refreshCalls++;
        await utf8.decoder.bind(req).join();
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'access_token': 'fresh-$refreshCalls', 'refresh_token': 'ref-$refreshCalls'}));
        await req.response.close();
        return;
      }
      final auth = req.headers.value('authorization') ?? '';
      if (req.method == 'PUT' && path == '/api/v1/transfers/t-auth/data') {
        putAttempts++;
        final body = <int>[];
        await for (final ch in req) {
          body.addAll(ch);
        }
        if (!auth.startsWith('Bearer fresh-')) {
          req.response.statusCode = 401;
          await req.response.close();
          return;
        }
        if (putAttempts == 2) {
          req.response.statusCode = 408;
          await req.response.close();
          return;
        }
        uploaded = body;
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && path == '/api/v1/transfers/t-auth/data') {
        getAttempts++;
        if (!auth.startsWith('Bearer fresh-')) {
          req.response.statusCode = 401;
          await req.response.close();
          return;
        }
        if (getAttempts == 2) {
          req.response.statusCode = 408;
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 200
          ..headers.contentLength = payload.length
          ..add(payload);
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    final task = Transfer(
      id: 't-auth',
      sender: 'mac',
      receiver: 'win',
      fileName: 'doc.bin',
      size: payload.length,
      status: 'ACCEPTED',
      createdAt: DateTime.now(),
      sha256: sum,
    );

    final upApi = ApiClient(baseUrl: 'http://127.0.0.1:${server.port}', tokens: Tokens('expired', 'ref0'));
    await relayUpload(upApi, task, src.path, (_) {});
    expect(putAttempts, 3, reason: '401 -> refresh -> 408 -> retry -> 200');
    expect(uploaded, payload);

    final downApi = ApiClient(baseUrl: 'http://127.0.0.1:${server.port}', tokens: Tokens('expired', 'ref0'));
    final out = await relayDownload(downApi, task, saveDir, (_) {});
    expect(getAttempts, 3, reason: '401 -> refresh -> 408 -> retry -> 200');
    expect(out.status, DownloadStatus.saved);
    expect(File(out.path!).readAsBytesSync(), payload);
  });

  test('loadTransfers on sender resumes an outgoing ACCEPTED task whose transfer.accept was missed', () async {
    final payload = utf8.encode('sender missed transfer.accept over WS');
    final sum = sha256.convert(payload).toString();
    final src = File('${tmp.path}/missed_accept.txt')..writeAsBytesSync(payload);
    final uploaded = Completer<List<int>>();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'POST' && path == '/api/v1/transfers') {
        await utf8.decoder.bind(req).join();
        req.response
          ..statusCode = 201
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-snd', sender: 'mac', receiver: 'win', name: 'missed_accept.txt', size: payload.length, sum: sum, status: 'WAITING_ACCEPT')));
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && path == '/api/v1/transfers') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'transfers': [
              taskJson(id: 't-snd', sender: 'mac', receiver: 'win', name: 'missed_accept.txt', size: payload.length, sum: sum, status: 'ACCEPTED'),
            ],
          }));
        await req.response.close();
        return;
      }
      if (req.method == 'PUT' && path == '/api/v1/transfers/t-snd/data') {
        final bytes = <int>[];
        await for (final ch in req) {
          bytes.addAll(ch);
        }
        if (!uploaded.isCompleted) uploaded.complete(bytes);
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'mac',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
      'transfer_mode': 'relay',
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    final store = c.read(storeProvider.notifier);

    await store.sendFile('win', src.path);
    // Simulate WS reconnecting after missing transfer.accept: loadTransfers sees ACCEPTED.
    await store.loadTransfers();
    final got = await uploaded.future.timeout(const Duration(seconds: 5));
    expect(got, payload);
  });

  test('relay download retries transient POST /complete 503 instead of stranding VERIFYING', () async {
    final payload = utf8.encode('verified file waiting on complete');
    final sum = sha256.convert(payload).toString();
    final saveDir = Directory('${tmp.path}/complete_retry');
    var completeCalls = 0;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'POST' && path == '/api/v1/transfers/t-comp/accept') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-comp', sender: 'mac', receiver: 'win', name: 'doc.txt', size: payload.length, sum: sum, status: 'ACCEPTED')));
        await req.response.close();
        return;
      }
      if (req.method == 'GET' && path == '/api/v1/transfers/t-comp/data') {
        req.response
          ..statusCode = 200
          ..headers.contentLength = payload.length
          ..add(payload);
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/api/v1/transfers/t-comp/complete') {
        completeCalls++;
        if (completeCalls == 1) {
          req.response
            ..statusCode = 503
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'code': 'unavailable', 'message': 'try again'}));
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-comp', sender: 'mac', receiver: 'win', name: 'doc.txt', size: payload.length, sum: sum, status: 'COMPLETED')));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'win',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': saveDir.path,
      'transfer_mode': 'relay',
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    final store = c.read(storeProvider.notifier);

    final offer = Transfer.fromJson(taskJson(id: 't-comp', sender: 'mac', receiver: 'win', name: 'doc.txt', size: payload.length, sum: sum, status: 'WAITING_ACCEPT'));
    await store.accept(offer);
    await until(() => completeCalls >= 2, what: 'POST /complete retry');
    expect(completeCalls, 2);
  });

  test('missing source file on upload cancels task and reports error', () async {
    final payload = utf8.encode('disappearing source file');
    final sum = sha256.convert(payload).toString();
    final src = File('${tmp.path}/gone_later.txt')..writeAsBytesSync(payload);
    final cancelled = Completer<void>();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'POST' && path == '/api/v1/transfers') {
        await utf8.decoder.bind(req).join();
        req.response
          ..statusCode = 201
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-gone', sender: 'mac', receiver: 'win', name: 'gone_later.txt', size: payload.length, sum: sum, status: 'WAITING_ACCEPT')));
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/api/v1/transfers/t-gone/cancel') {
        if (!cancelled.isCompleted) cancelled.complete();
        req.response.statusCode = 200;
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'mac',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
      'transfer_mode': 'relay',
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    final store = c.read(storeProvider.notifier);

    await store.sendFile('win', src.path);
    src.deleteSync(); // file removed before receiver accepts
    store.debugEvent('transfer.accept', taskJson(id: 't-gone', sender: 'mac', receiver: 'win', name: 'gone_later.txt', size: payload.length, sum: sum, status: 'ACCEPTED'));

    await cancelled.future.timeout(const Duration(seconds: 5));
    expect(c.read(storeProvider).error, isNotNull);
  });

  test('stop() prevents in-flight loadDevices from repopulating devices after logout', () async {
    final release = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      if (req.method == 'GET' && req.uri.path == '/api/v1/devices') {
        await release.future;
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'devices': [
              {'id': 'mac', 'name': 'Mac', 'device_type': 'macos', 'os_version': '', 'app_version': '0.1', 'status': 'online', 'current': true},
            ],
          }));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'mac',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    final store = c.read(storeProvider.notifier);

    final fut = store.loadDevices();
    store.stop();
    release.complete();
    await fut;

    expect(c.read(storeProvider).devices, isEmpty);
  });

  test('loadHistory preserves WS messages received while GET /messages is in flight', () async {
    final release = Completer<void>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      if (req.method == 'GET' && req.uri.path == '/api/v1/messages') {
        await release.future;
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'messages': [
              {
                'id': 'm1',
                'client_msg_id': 'c1',
                'from_device_id': 'win',
                'to_device_id': 'mac',
                'type': 'text',
                'content': 'older',
                'created_at': '2026-10-09T10:00:00Z',
              },
            ],
          }));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'mac',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    final store = c.read(storeProvider.notifier);

    final fut = store.loadHistory('win');
    // A brand-new message arrives via WS before the HTTP snapshot completes.
    store.debugEvent('message.receive', {
      'id': 'm2',
      'client_msg_id': 'c2',
      'from_device_id': 'win',
      'to_device_id': 'mac',
      'type': 'text',
      'content': 'concurrent-ws',
      'created_at': '2026-10-09T10:00:05Z',
    });
    release.complete();
    await fut;

    final msgs = c.read(storeProvider).messages['win'] ?? const [];
    expect(msgs.map((m) => m.clientId), containsAll(['c1', 'c2']));
  });

  test('loadHistory does not append evicted older messages to the bottom of the chat', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      if (req.method == 'GET' && req.uri.path == '/api/v1/messages') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'messages': [
              {
                'id': 'm-new',
                'client_msg_id': 'c-new',
                'from_device_id': 'win',
                'to_device_id': 'mac',
                'type': 'text',
                'content': 'newest',
                'created_at': '2026-10-09T10:10:00Z',
              },
              {
                'id': 'm-mid',
                'client_msg_id': 'c-mid',
                'from_device_id': 'win',
                'to_device_id': 'mac',
                'type': 'text',
                'content': 'middle',
                'created_at': '2026-10-09T10:05:00Z',
              },
            ],
          }));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'mac',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));
    final store = c.read(storeProvider.notifier);

    // Pre-populate an older message outside the latest server window.
    store.debugEvent('message.receive', {
      'id': 'm-old',
      'client_msg_id': 'c-old',
      'from_device_id': 'win',
      'to_device_id': 'mac',
      'type': 'text',
      'content': 'evicted-old',
      'created_at': '2026-10-09T09:00:00Z',
    });

    await store.loadHistory('win');
    final msgs = c.read(storeProvider).messages['win'] ?? const [];
    expect(msgs.map((m) => m.clientId).toList(), ['c-mid', 'c-new']);
  });

  test('loadTransfers completes an active LAN task whose verified file is already saved on disk', () async {
    final completeBody = Completer<Map<String, dynamic>>();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((req) async {
      final path = req.uri.path;
      if (req.method == 'GET' && path == '/api/v1/transfers') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'transfers': [
              {
                ...taskJson(id: 't-lan-done', sender: 'mac', receiver: 'win', name: 'done.bin', size: 10, sum: '0' * 64, status: 'TRANSFERRING'),
                'mode': 'lan',
              },
            ],
          }));
        await req.response.close();
        return;
      }
      if (req.method == 'POST' && path == '/api/v1/transfers/t-lan-done/complete') {
        final raw = await utf8.decoder.bind(req).join();
        if (!completeBody.isCompleted) {
          completeBody.complete(jsonDecode(raw) as Map<String, dynamic>);
        }
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(taskJson(id: 't-lan-done', sender: 'mac', receiver: 'win', name: 'done.bin', size: 10, sum: '0' * 64, status: 'COMPLETED')));
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      await req.response.close();
    });

    SharedPreferences.setMockInitialValues({
      'device_id': 'win',
      'username': 'u',
      'server_url': 'http://127.0.0.1:${server.port}',
      'save_dir': tmp.path,
      'saved_paths': jsonEncode({'t-lan-done': '${tmp.path}/done.bin'}),
    });
    final prefs = await SharedPreferences.getInstance();
    final c = ProviderContainer(overrides: [
      prefsProvider.overrideWithValue(prefs),
      secretsProvider.overrideWithValue(Secrets.memory({'access': 'tok', 'refresh': 'ref'})),
    ]);
    addTearDown(c.dispose);
    c.read(sessionProvider.notifier).restoreTokens(c.read(apiProvider));

    await c.read(storeProvider.notifier).loadTransfers();
    final body = await completeBody.future.timeout(const Duration(seconds: 5));
    expect(body['via'], 'lan');
    await until(() => c.read(storeProvider).transfers.single.status == 'COMPLETED', what: 'status completed');
  });
}

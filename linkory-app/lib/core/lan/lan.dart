// Same-network direct transfer (PRD 4.7, V1.1).
//
// Wire protocol "LNK1" (see linkory-protocol/PROTOCOL.md §6). Both ends already share a per-task
// 32-byte secret delivered by the server over their authenticated sessions, so:
//   sender → receiver : "LNK1" | task_id(16) | nonceS(16)
//   receiver → sender : nonceR(16) | offset(u64) | HMAC(secret, "R"|id|nonceS|nonceR|offset)
//   sender → receiver : HMAC(secret, "S"|id|nonceS|nonceR|offset)
//   then frames [u32 len][ChaCha20-Poly1305(type|payload)], key = HKDF(secret, nonceS|nonceR),
//   nonce = counter. type 0 = data, 1 = end. Finally receiver → sender: 1 byte (1 = verified OK).
// `offset` is how many bytes the receiver already holds (resume).
import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:cryptography/cryptography.dart';

/// Diagnostics sink (set by the app to its log); never receives secrets or file contents.
void Function(String message)? lanLog;

const _magic = [0x4c, 0x4e, 0x4b, 0x31]; // "LNK1"
const lanChunk = 256 * 1024;

const _handshakeTimeout = Duration(seconds: 10); // each step of the HMAC handshake
const _frameTimeout = Duration(seconds: 30); // the next frame header / body while receiving
const _finalAckTimeout = Duration(seconds: 60); // the receiver verifies the whole file before acking
const _maxFrame = lanChunk + 64;
const _maxConnections = 32;
const _readerHighWater = 1 << 20; // pause socket reads when 1 MiB is buffered
const _readerLowWater = 512 * 1024;
final _rnd = Random.secure();

Uint8List _rand(int n) =>
    Uint8List.fromList(List.generate(n, (_) => _rnd.nextInt(256)));

int _hexNibble(int codeUnit) {
  if (codeUnit >= 0x30 && codeUnit <= 0x39) return codeUnit - 0x30;
  if (codeUnit >= 0x61 && codeUnit <= 0x66) return codeUnit - 0x61 + 10;
  if (codeUnit >= 0x41 && codeUnit <= 0x46) return codeUnit - 0x41 + 10;
  throw const FormatException('invalid hex character');
}

Uint8List hexToBytes(String h) {
  if (h.length.isOdd) throw const FormatException('odd hex length');
  final out = Uint8List(h.length >> 1);
  for (var i = 0; i < out.length; i++) {
    out[i] = (_hexNibble(h.codeUnitAt(i * 2)) << 4) |
        _hexNibble(h.codeUnitAt(i * 2 + 1));
  }
  return out;
}

Uint8List uuidBytes(String uuid) {
  final h = uuid.replaceAll('-', '');
  if (h.length != 32) throw const FormatException('invalid uuid');
  return hexToBytes(h);
}

Uint8List _u64(int v) => (ByteData(8)..setUint64(0, v)).buffer.asUint8List();

Uint8List _packFrame(Uint8List f) {
  final pkt = Uint8List(4 + f.length);
  ByteData.sublistView(pkt, 0, 4).setUint32(0, f.length);
  pkt.setRange(4, pkt.length, f);
  return pkt;
}

Uint8List _proof(
  Uint8List secret,
  String role,
  Uint8List id,
  Uint8List ns,
  Uint8List nr,
  int offset,
) {
  final h = c.Hmac(c.sha256, secret);
  return Uint8List.fromList(
    h.convert([
      ...utf8.encode(role),
      ...id,
      ...ns,
      ...nr,
      ..._u64(offset),
    ]).bytes,
  );
}

bool _eq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// Buffered exact-length reads over a socket stream with bounded backpressure.
class _Reader {
  _Reader(Stream<Uint8List> s) {
    _sub = s.listen(
      (d) {
        if (d.isEmpty) return;
        _q.addLast(d);
        _have += d.length;
        if (_have >= _readerHighWater && !_paused) {
          _paused = true;
          _sub.pause();
        }
        _wake();
      },
      onDone: () {
        _closed = true;
        _wake();
      },
      onError: (Object e) {
        _closed = true;
        _wake();
      },
    );
  }
  late final StreamSubscription<Uint8List> _sub;
  final _q = Queue<Uint8List>();
  int _have = 0;
  bool _paused = false;
  bool _closed = false;
  Completer<void>? _w;

  void _wake() {
    final w = _w;
    _w = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  Future<Uint8List> read(
    int n, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (_have < n) {
      if (_closed) throw const SocketException('connection closed');
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('read timeout');
      _w = Completer<void>();
      await _w!.future.timeout(left);
    }
    final out = Uint8List(n);
    var o = 0;
    while (o < n) {
      final h = _q.removeFirst();
      final take = min(h.length, n - o);
      out.setRange(o, o + take, h);
      o += take;
      if (take < h.length) {
        _q.addFirst(Uint8List.sublistView(h, take));
      }
    }
    _have -= n;
    if (_paused && _have < _readerLowWater && !_closed) {
      _paused = false;
      _sub.resume();
    }
    return out;
  }

  Future<void> cancel() => _sub.cancel();
}

class _Aead {
  _Aead(this._key);
  final SecretKey _key;
  final _alg = Chacha20.poly1305Aead();
  int _n = 0;

  static Future<_Aead> derive(
    Uint8List secret,
    Uint8List ns,
    Uint8List nr,
  ) async {
    final salt = Uint8List(ns.length + nr.length)
      ..setRange(0, ns.length, ns)
      ..setRange(ns.length, ns.length + nr.length, nr);
    final k = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(secret),
      nonce: salt,
      info: utf8.encode('linkory-lan-v1'),
    );
    return _Aead(k);
  }

  Uint8List _nonce() {
    final b = Uint8List(12);
    ByteData.sublistView(b).setUint64(4, _n++);
    return b;
  }

  Future<Uint8List> seal(int type, List<int> payload) async {
    final plain = Uint8List(1 + payload.length);
    plain[0] = type;
    if (payload.isNotEmpty) plain.setRange(1, plain.length, payload);
    final box = await _alg.encrypt(plain, secretKey: _key, nonce: _nonce());
    final ct = box.cipherText;
    final mac = box.mac.bytes;
    final out = Uint8List(ct.length + mac.length);
    out.setRange(0, ct.length, ct);
    out.setRange(ct.length, out.length, mac);
    return out;
  }

  Future<(int, Uint8List)> open(Uint8List frame) async {
    if (frame.length < 17) throw const FormatException('short frame');
    final box = SecretBox(
      Uint8List.sublistView(frame, 0, frame.length - 16),
      nonce: _nonce(),
      mac: Mac(Uint8List.sublistView(frame, frame.length - 16)),
    );
    final plain = await _alg.decrypt(box, secretKey: _key);
    if (plain.isEmpty) throw const FormatException('empty frame');
    final body = plain is Uint8List
        ? Uint8List.sublistView(plain, 1)
        : Uint8List.fromList(plain.sublist(1));
    return (plain[0], body);
  }
}

// ---- sender ---------------------------------------------------------------------------------

/// ok = delivered and verified; rejected = peer refused (hash/size mismatch); failed = connection
/// broke mid-way (worth retrying, the receiver keeps what it has); unreachable = no candidate
/// address answered the handshake (not on the same network: go straight to the relay).
enum LanSendOutcome { ok, rejected, failed, unreachable }

class _Hs {
  _Hs(this.sock, this.reader, this.ns, this.nr, this.offset);
  final Socket sock;
  final _Reader reader;
  final Uint8List ns, nr;
  final int offset;
  void drop() {
    unawaited(reader.cancel());
    sock.destroy();
  }
}

/// Connects to the receiver's candidate addresses and streams [file] (resuming at the receiver's
/// offset). Returns `ok` only when the receiver confirms size + SHA-256.
Future<LanSendOutcome> lanSend({
  required List<String> addrs,
  required int port,
  required String taskId,
  required Uint8List secret,
  required File file,
  void Function(int bytes)? onProgress,
  Duration connectTimeout = const Duration(seconds: 2),
  bool Function()? cancelled,
}) async {
  final id = uuidBytes(taskId);
  // Race all candidates through the authenticated handshake: a middlebox that merely accepts TCP
  // connections (VPN/proxy TUN, router) must not win over the real peer.
  final hs = await _handshakeAny(addrs, port, connectTimeout, id, secret);
  if (hs == null) {
    lanLog?.call(
      'send: no candidate completed the handshake (${addrs.join(',')}:$port)',
    );
    return LanSendOutcome.unreachable;
  }
  final sock = hs.sock,
      r = hs.reader,
      ns = hs.ns,
      nr = hs.nr,
      offset = hs.offset;
  try {
    sock.add(_proof(secret, 'S', id, ns, nr, offset));
    final len = await file.length();
    if (offset < 0 || offset > len) return LanSendOutcome.failed;

    final aead = await _Aead.derive(secret, ns, nr);
    var sent = offset;
    onProgress?.call(sent);
    final raf = await file.open();
    try {
      await raf.setPosition(offset);
      while (sent < len) {
        if (cancelled?.call() == true) return LanSendOutcome.failed;
        final buf = await raf.read(min(lanChunk, len - sent));
        if (buf.isEmpty) return LanSendOutcome.failed;
        final f = await aead.seal(0, buf);
        sock.add(_packFrame(f));
        sent += buf.length;
        onProgress?.call(sent);
        await sock.flush().timeout(_frameTimeout); // back-pressure: keep memory flat
      }
    } finally {
      await raf.close();
    }
    final end = await aead.seal(1, const []);
    sock.add(_packFrame(end));
    await sock.flush().timeout(_frameTimeout);
    final ack = await r.read(1, timeout: _finalAckTimeout);
    return ack[0] == 1 ? LanSendOutcome.ok : LanSendOutcome.rejected;
  } catch (e) {
    lanLog?.call(
      'send: ${e.runtimeType} ${e is SocketException ? e.message : ''}',
    );
    return LanSendOutcome.failed;
  } finally {
    await r.cancel();
    sock.destroy();
  }
}

/// Connect + hello + verify the receiver's proof, for every candidate in parallel; first verified wins.
Future<_Hs?> _handshakeAny(
  List<String> addrs,
  int port,
  Duration timeout,
  Uint8List id,
  Uint8List secret,
) async {
  if (addrs.isEmpty) return null;
  final done = Completer<_Hs?>();
  var pending = addrs.length;

  Future<void> attempt(String addr) async {
    _Hs? hs;
    Socket? sock;
    _Reader? r;
    try {
      sock = await Socket.connect(addr, port, timeout: timeout);
      sock.done.ignore(); // writes to a hung-up peer surface here; the read side reports the failure
      sock.setOption(SocketOption.tcpNoDelay, true);
      r = _Reader(sock);
      final ns = _rand(16);
      sock.add([..._magic, ...id, ...ns]);
      final head = await r.read(
        16 + 8 + 32,
        timeout: timeout + const Duration(seconds: 3),
      );
      final nr = head.sublist(0, 16);
      final offset = ByteData.sublistView(head, 16, 24).getUint64(0);
      if (_eq(head.sublist(24), _proof(secret, 'R', id, ns, nr, offset))) {
        hs = _Hs(sock, r, ns, nr, offset);
      }
    } catch (_) {}
    if (hs != null && !done.isCompleted) {
      done.complete(hs);
      return;
    }
    if (hs != null) {
      hs.drop(); // a slower candidate that also reached the peer
    } else {
      unawaited(r?.cancel());
      sock?.destroy();
    }
    if (--pending == 0 && !done.isCompleted) done.complete(null);
  }

  for (final a in addrs) {
    unawaited(attempt(a));
  }
  return done.future;
}

// ---- receiver -------------------------------------------------------------------------------

/// What the listener needs to know about a task the user accepted.
class LanIncoming {
  LanIncoming({
    required this.taskId,
    required this.secret,
    required this.size,
    required this.sha256,
    required this.part,
  });
  final String taskId;
  final Uint8List secret;
  final int size;
  final String sha256; // lowercase hex
  final File part; // resumable temp file; kept on interrupted sessions
}

class LanHooks {
  LanHooks({
    required this.lookup,
    this.onStart,
    this.onProgress,
    required this.onVerified,
    this.onFailed,
  });

  /// Task by id, or null if not accepted by this device (connection is dropped).
  final LanIncoming? Function(String taskId) lookup;

  /// An authenticated sender connected (before any data).
  final void Function(String taskId)? onStart;
  final void Function(String taskId, int bytes)? onProgress;

  /// All bytes received and SHA-256 matched; the part file is complete. Return false to refuse
  /// (e.g. the rename failed) so the sender does not consider it delivered.
  final Future<bool> Function(String taskId, File part) onVerified;

  /// Session ended without a verified file ([corrupt] = hash/size mismatch, part was removed).
  final void Function(String taskId, {required bool corrupt})? onFailed;
}

class LanListener {
  LanListener._(this._server, this._hooks) {
    _server.listen(_handle);
  }
  final ServerSocket _server;
  final LanHooks _hooks;
  final _active = <String>{};
  final _sockets = <Socket>{};
  bool _closed = false;

  int get port => _server.port;

  static Future<LanListener> bind(LanHooks hooks, {int port = 0}) async =>
      LanListener._(
        await ServerSocket.bind(InternetAddress.anyIPv4, port),
        hooks,
      );

  Future<void> close() async {
    _closed = true;
    await _server.close();
    for (final s in _sockets.toList()) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> _handle(Socket sock) async {
    if (_closed || _sockets.length >= _maxConnections) {
      sock.destroy();
      return;
    }
    _sockets.add(sock);
    sock.done.ignore();
    sock.setOption(SocketOption.tcpNoDelay, true);
    final r = _Reader(sock);
    String? tid;
    var authed = false;
    try {
      final hello = await r.read(
        4 + 16 + 16,
        timeout: _handshakeTimeout,
      );
      if (!_eq(hello.sublist(0, 4), _magic)) return;
      final id = hello.sublist(4, 20), ns = hello.sublist(20);
      final taskId = _fmtUuid(id);
      final task = _hooks.lookup(taskId);
      if (task == null) {
        lanLog?.call(
          'recv: task not served here (unknown or not accepted yet)',
        );
        return;
      }

      // Resume point = bytes already held. Never mutate disk or hash before the peer authenticates.
      var have = 0;
      try {
        if (await task.part.exists()) {
          final len = await task.part.length();
          if (len >= 0 && len <= task.size) have = len;
        }
      } catch (_) {
        have = 0;
      }
      final nr = _rand(16);
      sock.add([
        ...nr,
        ..._u64(have),
        ..._proof(task.secret, 'R', id, ns, nr, have),
      ]);
      final sp = await r.read(32, timeout: _handshakeTimeout);
      if (!_eq(sp, _proof(task.secret, 'S', id, ns, nr, have))) return;
      if (!_active.add(taskId)) {
        lanLog?.call('recv: task already has a live session');
        return;
      }
      tid = taskId;
      authed = true;
      _hooks.onStart?.call(taskId);

      final acc = _Hash();
      await task.part.parent.create(recursive: true);
      final aead = await _Aead.derive(task.secret, ns, nr);
      final raf = await task.part.open(
        mode: have > 0 ? FileMode.append : FileMode.write,
      );
      var got = have;
      var ended = false;
      try {
        if (have > 0) {
          final currentLen = await raf.length();
          if (currentLen < have) {
            throw const FileSystemException('part file shrank during handshake');
          }
          await raf.setPosition(0);
          var rem = have;
          while (rem > 0) {
            final chunk = await raf.read(min(1 << 20, rem));
            if (chunk.isEmpty) {
              throw const FileSystemException('part file shrank during handshake');
            }
            acc.add(chunk);
            rem -= chunk.length;
          }
          await raf.truncate(have);
          await raf.setPosition(have);
        }
        while (!ended) {
          final len = ByteData.sublistView(
            await r.read(4, timeout: _frameTimeout),
          ).getUint32(0);
          if (len > _maxFrame) throw const FormatException('frame too large');
          final (type, payload) = await aead.open(
            await r.read(len, timeout: _frameTimeout),
          );
          if (type == 1) {
            if (payload.isNotEmpty) {
              throw const FormatException('non-empty end frame');
            }
            ended = true;
          } else if (type == 0) {
            if (payload.length > task.size - got) {
              throw const FormatException('too many bytes');
            }
            if (payload.isNotEmpty) {
              await raf.writeFrom(payload);
              acc.add(payload);
              got += payload.length;
            }
            _hooks.onProgress?.call(taskId, got);
          } else {
            throw FormatException('unknown frame type $type');
          }
        }
      } finally {
        await raf.close();
      }
      final ok = got == task.size && acc.hex() == task.sha256;
      if (!ok) {
        try {
          await task.part.delete();
        } catch (_) {}
        sock.add(const [0]);
        try {
          await sock.flush().timeout(const Duration(seconds: 5));
        } catch (_) {}
        _hooks.onFailed?.call(taskId, corrupt: true);
        return;
      }
      final saved = await _hooks.onVerified(taskId, task.part);
      sock.add([saved ? 1 : 0]);
      await sock.flush().timeout(const Duration(seconds: 5));
      if (!saved) _hooks.onFailed?.call(taskId, corrupt: false);
    } catch (e) {
      lanLog?.call('recv: ${e.runtimeType}');
      if (authed && tid != null) {
        _hooks.onFailed?.call(tid, corrupt: false); // interrupted: part kept for resume
      }
    } finally {
      if (tid != null) _active.remove(tid);
      _sockets.remove(sock);
      await r.cancel();
      sock.destroy();
    }
  }
}

String _fmtUuid(List<int> b) {
  String h(int a, int z) =>
      b.sublist(a, z).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h(0, 4)}-${h(4, 6)}-${h(6, 8)}-${h(8, 10)}-${h(10, 16)}';
}

class _Hash {
  _Hash() {
    _in = c.sha256.startChunkedConversion(_Sink((d) => _d = d));
  }
  late final Sink<List<int>> _in;
  c.Digest? _d;
  void add(List<int> b) => _in.add(b);
  String hex() {
    _in.close();
    return _d.toString();
  }
}

class _Sink implements Sink<c.Digest> {
  _Sink(this.f);
  final void Function(c.Digest) f;
  @override
  void add(c.Digest d) => f(d);
  @override
  void close() {}
}

/// Private IPv4 addresses of this machine, for the server to hand to the peer.
Future<List<String>> localLanAddresses() async {
  final out = <String>[];
  try {
    for (final i in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    )) {
      for (final a in i.addresses) {
        if (!a.isLoopback &&
            (a.rawAddress[0] == 10 ||
                (a.rawAddress[0] == 172 && (a.rawAddress[1] & 0xf0) == 16) ||
                (a.rawAddress[0] == 192 && a.rawAddress[1] == 168) ||
                (a.rawAddress[0] == 169 && a.rawAddress[1] == 254))) {
          out.add(a.address);
        }
      }
    }
  } catch (_) {}
  return out;
}

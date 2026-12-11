import 'dart:async';
import 'dart:convert' show ByteConversionSink;
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:http/http.dart' as http;

import 'api.dart';
import 'log.dart';
import 'models.dart';
import 'web/browser.dart';

/// Byte-moving half of a relay file transfer (`PUT/GET /transfers/{id}/data`), kept free of app state.
/// `AppStore` decides what to do with the outcome (report failure, record the saved path, ...).

/// Registers how to abort the transfer that is now running.
typedef OnCancel = void Function(void Function() cancel);

const _relayRetryDelay = Duration(seconds: 1);
const _maxRelayRetries = 2;

bool _retryableStatus(int code) => code == 408 || code == 500 || code == 503 || code == 504;

/// Coordinates aborting both the in-flight request and any pending retry pause.
class _CancelScope {
  bool cancelled = false;
  void Function()? _abort;
  Completer<void>? _wait;

  void setAbort(void Function()? fn) {
    _abort = fn;
    if (cancelled) fn?.call();
  }

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    _abort?.call();
    if (_wait != null && !_wait!.isCompleted) _wait!.complete();
  }

  Future<bool> pause(Duration d) async {
    if (cancelled) return false;
    final c = Completer<void>();
    _wait = c;
    final t = Timer(d, () {
      if (!c.isCompleted) c.complete();
    });
    await c.future;
    t.cancel();
    _wait = null;
    return !cancelled;
  }
}

enum RelayUploadStatus { ok, fileError, failed, aborted }

enum DownloadStatus { saved, checksumMismatch, diskFull, writeError, aborted }

class DownloadOutcome {
  const DownloadOutcome(this.status, [this.path]);
  final DownloadStatus status;
  final String? path; // set when saved to disk (not for the browser edition)
}

final _safeTaskIdRe = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final _invalidFileCharsRe = RegExp(r'[<>:"/\\|?*\x00-\x1F\x7F]');
final _winReservedRe = RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$', caseSensitive: false);

/// Returns true only when [id] is safe to embed inside a temp file name without escaping directories.
bool isSafeTaskId(String id) => _safeTaskIdRe.hasMatch(id);

/// Strips directory traversal segments, illegal/control characters, and Windows reserved device
/// names so a peer-supplied file name cannot escape the download directory or fail to save.
String sanitizeFileName(String raw) {
  var name = raw.replaceAll('\\', '/');
  final slash = name.lastIndexOf('/');
  if (slash >= 0) name = name.substring(slash + 1);
  name = name.replaceAll(_invalidFileCharsRe, '_').trim();
  while (name.endsWith('.') || name.endsWith(' ')) {
    name = name.substring(0, name.length - 1);
  }
  if (name.isEmpty || name == '.' || name == '..') return 'file';
  final dot = name.indexOf('.');
  final base = dot >= 0 ? name.substring(0, dot) : name;
  if (_winReservedRe.hasMatch(base)) name = '_$name';
  if (name.length > 200) {
    final lastDot = name.lastIndexOf('.');
    if (lastDot > 0 && name.length - lastDot <= 24) {
      final ext = name.substring(lastDot);
      name = '${name.substring(0, 200 - ext.length)}$ext';
    } else {
      name = name.substring(0, 200);
    }
  }
  return name;
}

/// SHA-256 of a byte stream, streamed so large files are never held in memory.
Future<String> sha256Hex(Stream<List<int>> bytes) async => (await crypto.sha256.bind(bytes).first).toString();

/// Sender: stream [path] to the relay with true socket backpressure. Proactively refreshes expiring
/// JWTs, retries 401 after refreshing, and retries transient pre-transfer errors (408/5xx).
Future<RelayUploadStatus> relayUpload(ApiClient api, Transfer t, String path, OnCancel onCancel) async {
  final scope = _CancelScope();
  onCancel(scope.cancel);
  final file = File(path);
  if (!await file.exists()) {
    Log.warn('transfer', 'upload source file missing');
    return RelayUploadStatus.fileError;
  }
  await api.ensureFreshToken();
  var refreshed = false;
  var retries = 0;
  while (!scope.cancelled) {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    scope.setAbort(() => client.close(force: true));
    try {
      final req = await client.openUrl('PUT', api.uri('/transfers/${t.id}/data'));
      api.authHeaders().forEach(req.headers.set);
      req.headers.set('Content-Type', 'application/octet-stream');
      req.contentLength = t.size;
      req.bufferOutput = false;
      HttpClientResponse? res;
      try {
        await req.addStream(file.openRead());
        res = await req.close();
      } on FileSystemException {
        rethrow;
      } catch (_) {
        if (scope.cancelled) rethrow;
        // When the server rejects early (e.g. 401/408) and closes the socket mid-upload,
        // calling req.close() finishes the request sink so we immediately read the HTTP status.
        try {
          res = await req.close().timeout(const Duration(seconds: 2));
        } catch (_) {}
        if (res == null) rethrow;
      }
      await res.drain<void>();
      if (res.statusCode == 200) return RelayUploadStatus.ok;
      if (scope.cancelled) return RelayUploadStatus.aborted;
      if (res.statusCode == 401 && !refreshed) {
        refreshed = true;
        if (await api.refreshToken()) continue;
      }
      if (_retryableStatus(res.statusCode) && retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
        retries++;
        continue;
      }
      Log.warn('transfer', 'upload failed status=${res.statusCode}');
      return RelayUploadStatus.failed;
    } on FileSystemException catch (e) {
      Log.warn('transfer', 'upload file error: ${e.runtimeType}');
      return RelayUploadStatus.fileError;
    } catch (e) {
      if (scope.cancelled) return RelayUploadStatus.aborted;
      // An early 401 from Go's HTTP server on a large PUT closes the TCP connection with RST
      // before the client reads the 401 headers, surfacing as SocketException/HttpException.
      if (!refreshed) {
        refreshed = true;
        if (await api.refreshToken()) continue;
      }
      if (retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
        retries++;
        continue;
      }
      Log.warn('transfer', 'upload aborted: ${e.runtimeType}');
      return RelayUploadStatus.failed;
    } finally {
      scope.setAbort(null);
      client.close(force: true);
    }
  }
  return RelayUploadStatus.aborted;
}

/// Receiver: write a .part temp file with backpressure, verify SHA-256, then rename (PRD 4.6 rules).
Future<DownloadOutcome> relayDownload(ApiClient api, Transfer t, Directory dir, OnCancel onCancel) async {
  if (!isSafeTaskId(t.id)) return const DownloadOutcome(DownloadStatus.writeError);
  final scope = _CancelScope();
  onCancel(scope.cancel);
  await api.ensureFreshToken();
  var refreshed = false;
  var retries = 0;
  File? part;
  while (!scope.cancelled) {
    final client = http.Client();
    scope.setAbort(client.close);
    var streaming = false;
    try {
      await dir.create(recursive: true);
      part = File('${dir.path}${Platform.pathSeparator}.${t.id}.part');
      final res = await client.send(http.Request('GET', api.uri('/transfers/${t.id}/data'))..headers.addAll(api.authHeaders()));
      if (res.statusCode != 200) {
        await res.stream.drain<void>();
        if (scope.cancelled) return const DownloadOutcome(DownloadStatus.aborted);
        if (res.statusCode == 401 && !refreshed) {
          refreshed = true;
          if (await api.refreshToken()) continue;
        }
        if (_retryableStatus(res.statusCode) && retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
          retries++;
          continue;
        }
        Log.warn('transfer', 'download failed status=${res.statusCode}');
        return const DownloadOutcome(DownloadStatus.aborted);
      }
      streaming = true;
      final raf = await part.open(mode: FileMode.write);
      final hash = _Hasher();
      try {
        await for (final chunk in res.stream) {
          await raf.writeFrom(chunk);
          hash.add(chunk);
        }
      } finally {
        await raf.close();
      }
      if (!hash.matches(t)) {
        await _tryDelete(part);
        return const DownloadOutcome(DownloadStatus.checksumMismatch);
      }
      final target = await uniqueTarget(dir, t.fileName);
      await part.rename(target.path);
      return DownloadOutcome(DownloadStatus.saved, target.path);
    } on FileSystemException catch (e) {
      await _tryDelete(part);
      return DownloadOutcome(e.message.contains('space') ? DownloadStatus.diskFull : DownloadStatus.writeError);
    } catch (e) {
      await _tryDelete(part);
      if (scope.cancelled) return const DownloadOutcome(DownloadStatus.aborted);
      if (!streaming && retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
        retries++;
        continue;
      }
      Log.warn('transfer', 'download aborted: ${e.runtimeType}');
      return const DownloadOutcome(DownloadStatus.aborted);
    } finally {
      scope.setAbort(null);
      client.close();
    }
  }
  return const DownloadOutcome(DownloadStatus.aborted);
}

/// Browser edition upload.
Future<void> webUpload(ApiClient api, Transfer t, BrowserFile f, OnCancel onCancel) async {
  final scope = _CancelScope();
  onCancel(scope.cancel);
  await api.ensureFreshToken();
  var refreshed = false;
  var retries = 0;
  while (!scope.cancelled) {
    try {
      final up = browserUpload(api.uri('/transfers/${t.id}/data').toString(), {...api.authHeaders(), 'Content-Type': 'application/octet-stream'}, f);
      scope.setAbort(up.abort);
      final status = await up.status;
      scope.setAbort(null);
      if (status == 200 || scope.cancelled) return;
      if (status == 401 && !refreshed) {
        refreshed = true;
        if (await api.refreshToken()) continue;
      }
      if ((status == 0 || _retryableStatus(status)) && retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
        retries++;
        continue;
      }
      Log.warn('transfer', 'web upload failed status=$status');
      return;
    } catch (e) {
      scope.setAbort(null);
      if (scope.cancelled) return;
      if (retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
        retries++;
        continue;
      }
      Log.warn('transfer', 'web upload aborted: ${e.runtimeType}');
      return;
    }
  }
}

/// Browser edition download: streams into [target], which is finished only when the checksum matches.
Future<DownloadOutcome> webDownload(ApiClient api, Transfer t, BrowserSaveTarget target, OnCancel onCancel) async {
  final scope = _CancelScope();
  onCancel(scope.cancel);
  await api.ensureFreshToken();
  var refreshed = false;
  var retries = 0;
  while (!scope.cancelled) {
    var streaming = false;
    try {
      final res = await browserFetch(
        api.uri('/transfers/${t.id}/data').toString(),
        api.authHeaders(),
        onAbort: scope.setAbort,
      );
      scope.setAbort(res.abort);
      if (res.status != 200) {
        res.abort();
        scope.setAbort(null);
        if (scope.cancelled) break;
        if (res.status == 401 && !refreshed) {
          refreshed = true;
          if (await api.refreshToken()) continue;
        }
        if (_retryableStatus(res.status) && retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
          retries++;
          continue;
        }
        Log.warn('transfer', 'web download failed status=${res.status}');
        break;
      }
      streaming = true;
      final hash = _Hasher();
      var writing = false;
      try {
        await for (final chunk in res.body) {
          writing = true;
          await target.write(chunk);
          writing = false;
          hash.add(chunk);
        }
      } catch (e) {
        scope.setAbort(null);
        await target.abort();
        if (writing) {
          Log.warn('transfer', 'web download write error: ${e.runtimeType}');
          return const DownloadOutcome(DownloadStatus.writeError);
        }
        if (!scope.cancelled) Log.warn('transfer', 'download aborted: ${e.runtimeType}');
        return const DownloadOutcome(DownloadStatus.aborted);
      }
      scope.setAbort(null);
      if (!hash.matches(t)) {
        await target.abort();
        return const DownloadOutcome(DownloadStatus.checksumMismatch);
      }
      try {
        await target.finish();
      } catch (e) {
        await target.abort();
        Log.warn('transfer', 'web download finish error: ${e.runtimeType}');
        return const DownloadOutcome(DownloadStatus.writeError);
      }
      return const DownloadOutcome(DownloadStatus.saved);
    } catch (e) {
      scope.setAbort(null);
      if (!streaming && !scope.cancelled && retries < _maxRelayRetries && await scope.pause(_relayRetryDelay)) {
        retries++;
        continue;
      }
      if (!scope.cancelled) Log.warn('transfer', 'download aborted: ${e.runtimeType}');
      break;
    }
  }
  await target.abort();
  return const DownloadOutcome(DownloadStatus.aborted);
}

/// Name conflicts never overwrite: "a.txt" -> "a (1).txt".
Future<File> uniqueTarget(Directory dir, String name) async {
  final safe = sanitizeFileName(name);
  final sep = Platform.pathSeparator;
  final dot = safe.lastIndexOf('.');
  final stem = dot > 0 ? safe.substring(0, dot) : safe;
  final ext = dot > 0 ? safe.substring(dot) : '';
  var f = File('${dir.path}$sep$safe');
  for (var i = 1; await f.exists(); i++) {
    f = File('${dir.path}$sep$stem ($i)$ext');
  }
  return f;
}

Future<void> _tryDelete(File? f) async {
  try {
    await f?.delete();
  } catch (_) {}
}

/// Incremental SHA-256 plus byte count, compared against what the sender announced.
class _Hasher {
  _Hasher() {
    _acc = crypto.sha256.startChunkedConversion(_Sink((d) => _digest = d));
  }
  late final ByteConversionSink _acc;
  crypto.Digest? _digest;
  int _n = 0;

  void add(List<int> chunk) {
    _acc.add(chunk);
    _n += chunk.length;
  }

  bool matches(Transfer t) {
    _acc.close();
    return _n == t.size && _digest.toString() == t.sha256;
  }
}

class _Sink implements Sink<crypto.Digest> {
  _Sink(this.f);
  final void Function(crypto.Digest) f;
  @override
  void add(crypto.Digest d) => f(d);
  @override
  void close() {}
}

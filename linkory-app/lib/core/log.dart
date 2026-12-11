import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'version.dart';

/// Local file log (PRD 4.10). Never log passwords, tokens or message/file contents (PRD §7).
class Log {
  static File? _file;
  static int _maxBytes = 2 * 1024 * 1024;
  static int _written = 0;

  @visibleForTesting
  static void setFileForTest(File f, {int maxBytes = 2 * 1024 * 1024}) {
    flush();
    _file = f;
    _maxBytes = maxBytes;
    _written = f.existsSync() ? f.lengthSync() : 0;
  }

  @visibleForTesting
  static void resetForTest() {
    flush();
    _file = null;
    _maxBytes = 2 * 1024 * 1024;
    _written = 0;
  }

  static String? get dir => _file?.parent.path;

  static void _rotate(File f) {
    final old = File('${f.path}.1');
    if (old.existsSync()) old.deleteSync();
    if (f.existsSync()) f.renameSync(old.path);
    _written = 0;
  }

  static Future<void> init() async {
    if (kIsWeb) return;
    try {
      final base = await getApplicationSupportDirectory();
      final d = Directory('${base.path}${Platform.pathSeparator}logs');
      await d.create(recursive: true);
      final f = File('${d.path}${Platform.pathSeparator}linkory.log');
      if (f.existsSync() && f.lengthSync() > _maxBytes) {
        _rotate(f);
      } else {
        _written = f.existsSync() ? f.lengthSync() : 0;
      }
      _file = f;
      info('app', 'started v$appVersion ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    } catch (_) {}
  }

  static void info(String tag, String msg) => _w('INFO', tag, msg);
  static void warn(String tag, String msg) => _w('WARN', tag, msg);
  static void error(String tag, Object e, [StackTrace? st]) => _w('ERROR', tag, '$e${st == null ? '' : '\n$st'}');

  static final _buf = StringBuffer();
  static Timer? _flushTimer;

  static void _w(String level, String tag, String msg) {
    debugPrint('[$level] $tag $msg');
    if (_file == null) return;
    _buf.write('${DateTime.now().toIso8601String()} $level $tag $msg\n');
    // Coalesce bursts into one write so logging never blocks the UI thread per line.
    _flushTimer ??= Timer(const Duration(milliseconds: 250), flush);
  }

  /// Writes everything buffered so far and rotates if the file grew past [_maxBytes]. Call before exit.
  static void flush() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_buf.isEmpty) return;
    final text = _buf.toString();
    _buf.clear();
    final f = _file;
    if (f == null) return;
    try {
      final bytes = utf8.encode(text);
      if (_written > 0 && _written + bytes.length > _maxBytes) {
        _rotate(f);
      }
      f.writeAsBytesSync(bytes, mode: FileMode.append);
      _written += bytes.length;
    } catch (_) {}
  }
}

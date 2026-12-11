import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import 'api.dart';
import 'lan/lan.dart';
import 'log.dart';
import 'notifications.dart';
import '../shared/format.dart';
import 'models.dart';
import 'realtime.dart';
import 'relay_transfer.dart';
import 'session.dart';
import 'version.dart';
import 'web/browser.dart';

enum Section { chats, devices, transfers, settings }

const _toastLifetime = Duration(seconds: 5);
const _lanReportEvery = Duration(seconds: 60); // re-report the LAN endpoint: the network may have changed
const _alertCoalesce = Duration(milliseconds: 600); // bursts of messages become one notification
const _ackTimeout = Duration(seconds: 15); // a sent message with no server ack is marked failed
const _lanRetryDelay = Duration(seconds: 1); // between direct-connect attempts
const _autoAcceptRetries = 2; // transient failures when auto-accepting an incoming offer
const _autoAcceptRetryDelay = Duration(seconds: 1);

/// Something that can be stopped: a running upload or download.
class _Handle {
  _Handle(this._stop);
  final void Function() _stop;
  void close() => _stop();
}

class AppState {
  const AppState({
    this.devices = const [],
    this.online = const {},
    this.selectedPeer,
    this.showingHome = true,
    this.messages = const {},
    this.transfers = const [],
    this.link = LinkState.closed,
    this.section = Section.chats,
    this.search = '',
    this.error,
    this.saveDir = '',
    this.transferMode = 'auto',
    this.autoAccept = true,
    this.unread = const {},
    this.notifyEnabled = true,
    this.notifyPreview = true,
  });
  final List<Device> devices;
  final Set<String> online;
  final String? selectedPeer;
  final bool showingHome;
  final Map<String, List<ChatMessage>> messages;
  final List<Transfer> transfers;
  final LinkState link;
  final Section section;
  final String search;
  final String? error;
  final String saveDir;

  /// auto = try same-network direct first, relay otherwise; lan = direct only; relay = server relay only.
  final String transferMode;

  /// Accept incoming files without asking (default). Offers only come from your own devices.
  final bool autoAccept;

  /// Unread messages / incoming files per conversation (peer device id → count), persisted.
  final Map<String, int> unread;

  /// Raise notifications for new messages; and whether they show the content (privacy).
  final bool notifyEnabled, notifyPreview;
  int get totalUnread => unread.values.fold(0, (a, b) => a + b);

  static const _keep = Object();

  AppState copyWith({
    List<Device>? devices,
    Set<String>? online,
    Object? selectedPeer = _keep,
    bool? showingHome,
    Map<String, List<ChatMessage>>? messages,
    List<Transfer>? transfers,
    LinkState? link,
    Section? section,
    String? search,
    Object? error = _keep,
    String? saveDir,
    String? transferMode,
    bool? autoAccept,
    Map<String, int>? unread,
    bool? notifyEnabled,
    bool? notifyPreview,
  }) =>
      AppState(
        devices: devices ?? this.devices,
        online: online ?? this.online,
        selectedPeer: identical(selectedPeer, _keep) ? this.selectedPeer : selectedPeer as String?,
        showingHome: showingHome ?? this.showingHome,
        messages: messages ?? this.messages,
        transfers: transfers ?? this.transfers,
        link: link ?? this.link,
        section: section ?? this.section,
        search: search ?? this.search,
        error: identical(error, _keep) ? this.error : error as String?,
        saveDir: saveDir ?? this.saveDir,
        transferMode: transferMode ?? this.transferMode,
        autoAccept: autoAccept ?? this.autoAccept,
        unread: unread ?? this.unread,
        notifyEnabled: notifyEnabled ?? this.notifyEnabled,
        notifyPreview: notifyPreview ?? this.notifyPreview,
      );

  Device? device(String id) => devices.where((d) => d.id == id).firstOrNull;
  bool isOnline(String id) => online.contains(id);
  List<Device> get peers => devices.where((d) => !d.current).toList();
  Device? get self => devices.where((d) => d.current).firstOrNull;
}

final realtimeProvider = Provider<Realtime>((ref) {
  final rt = Realtime(ref.read(apiProvider));
  ref.onDispose(rt.dispose);
  return rt;
});

/// A short in-app banner for a message that arrives while another conversation is open.
class Toast {
  const Toast({required this.id, required this.peerId, required this.title, required this.body, required this.count});
  final int id, count;
  final String peerId, title, body;
}

class ToastNotifier extends Notifier<Toast?> {
  Timer? _t;
  int _n = 0;
  @override
  Toast? build() {
    ref.onDispose(() => _t?.cancel());
    return null;
  }

  void show(String peerId, String title, String body, int count) {
    _t?.cancel();
    state = Toast(id: ++_n, peerId: peerId, title: title, body: body, count: count);
    _t = Timer(_toastLifetime, dismiss);
  }

  void dismiss() {
    _t?.cancel();
    if (state != null) state = null;
  }
}

final toastProvider = NotifierProvider<ToastNotifier, Toast?>(ToastNotifier.new);

final storeProvider = NotifierProvider<AppStore, AppState>(AppStore.new);

final _rnd = Random.secure();

String newUuid() {
  final r = List<int>.generate(16, (_) => _rnd.nextInt(256));
  r[6] = r[6] & 0x0f | 0x40;
  r[8] = r[8] & 0x3f | 0x80;
  String h(int a, int b) => r.sublist(a, b).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h(0, 4)}-${h(4, 6)}-${h(6, 8)}-${h(8, 10)}-${h(10, 16)}';
}

/// Single source of truth for devices, conversations, messages and file transfers.
class AppStore extends Notifier<AppState> {
  late final ApiClient _api = ref.read(apiProvider);
  late final Realtime _rt = ref.read(realtimeProvider);
  StreamSubscription<WsEvent>? _evSub;
  StreamSubscription<LinkState>? _stSub;
  String get _self => ref.read(sessionProvider).deviceId;

  @override
  AppState build() {
    ref.onDispose(() {
      _disposed = true;
      _epoch++;
      _evSub?.cancel();
      _stSub?.cancel();
      _cleanupResources();
    });
    final p = ref.read(prefsProvider);
    _savedPaths = _loadMap(p.getString('saved_paths'));
    _localPaths.addAll(_loadMap(p.getString('send_paths')));
    _hiddenMsgs = (p.getStringList('hidden_msgs') ?? const []).toSet();
    _hiddenTasks = (p.getStringList('hidden_tasks') ?? const []).toSet();
    // Becoming active again while a conversation is on screen reads it.
    ref.listen(appActiveProvider, (_, active) {
      if (active) _readVisible();
    });
    return AppState(
      saveDir: p.getString('save_dir') ?? _defaultSaveDir(),
      transferMode: p.getString('transfer_mode') ?? 'auto',
      autoAccept: p.getBool('auto_accept') ?? true,
      unread: _loadCounts(p.getString('unread_counts')),
      notifyEnabled: p.getBool('notify_enabled') ?? true,
      notifyPreview: p.getBool('notify_preview') ?? true,
    );
  }

  static Map<String, int> _loadCounts(String? raw) {
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as Map).map((k, v) => MapEntry('$k', (v as num).toInt()));
    } catch (_) {
      return {};
    }
  }

  late Map<String, String> _savedPaths; // receiver: task id -> saved file path
  late Set<String> _hiddenMsgs, _hiddenTasks; // locally deleted records (server history is kept)

  static Map<String, String> _loadMap(String? raw) {
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as Map).cast<String, String>();
    } catch (_) {
      return {};
    }
  }

  Future<void> _persist() async {
    final p = ref.read(prefsProvider);
    await p.setString('saved_paths', jsonEncode(_savedPaths));
    await p.setString('send_paths', jsonEncode(_localPaths));
    await p.setStringList('hidden_msgs', _hiddenMsgs.toList());
    await p.setStringList('hidden_tasks', _hiddenTasks.toList());
  }

  String _defaultSaveDir() {
    try {
      final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';
      final s = Platform.pathSeparator;
      return '$home${s}Downloads${s}Linkory';
    } catch (_) {
      return '';
    }
  }

  Future<void> start() async {
    final epoch = _epoch;
    lanLog = (m) => Log.info('lan', m);
    _evSub ??= _rt.events.listen(_onEvent);
    _stSub ??= _rt.stateStream.listen((s) {
      if (_disposed) return;
      state = state.copyWith(link: s);
      Log.info('ws', s.name);
      if (s == LinkState.connected) {
        refreshAll();
        unawaited(_reportLan(force: true)); // the server creates a fresh WS session with no LAN endpoint
      }
    });
    _rt.start();
    unawaited(ref.read(systemNotifierProvider).setUnread(state.totalUnread));
    await refreshAll();
    if (_disposed || epoch != _epoch) return;
    unawaited(_reportVersion());
    await _startLan();
  }

  /// After an update the server still lists the version this device first signed up with: tell it the current one.
  Future<void> _reportVersion() async {
    final epoch = _epoch;
    final me = state.devices.where((d) => d.current).firstOrNull;
    if (me == null || me.appVersion == appVersion) return;
    try {
      await _api.request('PATCH', '/devices/$_self', body: {'app_version': appVersion, 'os_version': osVersionString()});
      if (_disposed || epoch != _epoch) return;
      await loadDevices();
    } catch (_) {}
  }

  // ---- same-network direct transfer -------------------------------------------------------

  LanListener? _lan;
  Timer? _lanTimer;
  String _lastReport = '';
  final Set<String> _lanAccepted = {}; // tasks this device accepted: the only ones the listener serves
  final Set<String> _lanBusy = {}; // tasks with a live direct session
  final Set<String> _lanDone = {};
  final Map<String, Timer> _fallbackTimers = {};
  final Map<String, Timer> _ackTimers = {};
  final Map<String, DateTime> _lastProgressEmit = {};

  Future<void> _startLan() async {
    if (_lan != null || kIsWeb || state.transferMode == 'relay' || _disposed) return;
    final epoch = _epoch;
    try {
      final listener = await LanListener.bind(_lanHooks());
      if (_disposed || epoch != _epoch || state.transferMode == 'relay' || _lan != null) {
        unawaited(listener.close());
        return;
      }
      _lan = listener;
      Log.info('lan', 'listening on ${_lan!.port}');
      await _reportLan();
      if (_disposed || epoch != _epoch) return;
      _lanTimer?.cancel();
      _lanTimer = Timer.periodic(_lanReportEvery, (_) => _reportLan()); // network changes
    } catch (e) {
      Log.warn('lan', 'listener unavailable: ${e.runtimeType}');
    }
  }

  Future<void> _reportLan({bool force = false}) async {
    final l = _lan;
    if (l == null || _disposed || state.link != LinkState.connected) return;
    final addrs = await localLanAddresses();
    if (addrs.isEmpty || _disposed || _lan != l) return;
    final key = '${addrs.join(',')}:${l.port}';
    if (!force && key == _lastReport) return;
    if (_rt.send('lan.report', {'addrs': addrs, 'port': l.port})) _lastReport = key;
  }

  LanHooks _lanHooks() => LanHooks(
        lookup: (id) {
          if (!isSafeTaskId(id)) return null;
          final t = _transfer(id);
          if (t == null || t.receiver != _self || t.lanSecret.isEmpty || !_lanAccepted.contains(id)) return null;
          // Allow WAITING_ACCEPT while POST /accept is still in flight and _lanAccepted already approved it.
          if (t.status != 'WAITING_ACCEPT' && t.status != 'ACCEPTED' && t.status != 'TRANSFERRING') return null;
          try {
            return LanIncoming(
                taskId: id,
                secret: hexToBytes(t.lanSecret),
                size: t.size,
                sha256: t.sha256,
                part: File('${state.saveDir}${Platform.pathSeparator}.$id.lan.part'));
          } catch (_) {
            return null;
          }
        },
        onStart: (id) {
          _lanBusy.add(id);
          _fallbackTimers.remove(id)?.cancel();
          _active.remove(id)?.close(); // the sender will not use the relay while the direct path works
          _transfer(id)?.mode = 'lan';
          unawaited(_api.request('POST', '/transfers/$id/lan/start').then((_) {}, onError: (_) {}));
          Log.info('lan', 'direct session started');
        },
        onProgress: _applyProgress,
        onVerified: (id, part) async {
          final t = _transfer(id);
          if (t == null) return false;
          try {
            final target = await uniqueTarget(Directory(state.saveDir), t.fileName);
            await part.rename(target.path);
            _savedPaths[id] = target.path;
            t.savedPath = target.path;
            _lanDone.add(id); // file is verified & saved; never re-download a duplicate copy via relay
            unawaited(_persist());
          } catch (e) {
            Log.warn('lan', 'finalize rename failed: ${e.runtimeType}');
            return false;
          }
          // File is verified on disk: ack the sender immediately and report completion asynchronously
          // (reconcile on reconnect will retry if the server is temporarily unreachable).
          unawaited(_completeWithRetry(id, lan: true));
          return true;
        },
        onFailed: (id, {required corrupt}) {
          _lanBusy.remove(id);
          final t = _transfer(id);
          if (_disposed || t == null || !t.active || _lanDone.contains(id)) return;
          Log.warn('lan', 'direct session ended (corrupt=$corrupt)');
          if (state.transferMode == 'lan') {
            unawaited(_fail(t, 'direct transfer failed'));
            return;
          }
          // Give the sender a moment to reconnect and resume; otherwise pull through the relay.
          final epoch = _epoch;
          _fallbackTimers.remove(id)?.cancel();
          _fallbackTimers[id] = Timer(Duration(seconds: corrupt ? 0 : 5), () {
            _fallbackTimers.remove(id);
            if (_disposed || epoch != _epoch || state.transferMode == 'lan') return;
            final cur = _transfer(id);
            if (cur != null && cur.active && !_lanBusy.contains(id) && !_lanDone.contains(id) && !_active.containsKey(id)) {
              unawaited(_download(cur));
            }
          });
        },
      );

  Future<void> setAutoAccept(bool on) async {
    await ref.read(prefsProvider).setBool('auto_accept', on);
    state = state.copyWith(autoAccept: on);
    if (on && !kIsWeb) {
      for (final t in state.transfers) {
        if (t.status == 'WAITING_ACCEPT' && t.receiver == _self) unawaited(_autoAccept(t));
      }
    }
  }

  Future<void> setTransferMode(String mode) async {
    await ref.read(prefsProvider).setString('transfer_mode', mode);
    state = state.copyWith(transferMode: mode);
    if (mode == 'relay') {
      _lanTimer?.cancel();
      _lanTimer = null;
      await _lan?.close();
      _lan = null;
      _lastReport = '';
    } else {
      await _startLan();
    }
  }

  void _cleanupResources() {
    _lanTimer?.cancel();
    _lanTimer = null;
    unawaited(_lan?.close());
    _lan = null;
    _lastReport = '';
    for (final h in _active.values) {
      h.close();
    }
    _active.clear();
    for (final t in _fallbackTimers.values) {
      t.cancel();
    }
    _fallbackTimers.clear();
    for (final t in _ackTimers.values) {
      t.cancel();
    }
    _ackTimers.clear();
    for (final wt in _webTargets.values) {
      unawaited(wt.abort());
    }
    _webTargets.clear();
    _sample.clear();
    _lastProgressEmit.clear();
    _clearAlerts();
  }

  void stop() {
    _epoch++;
    _rt.stop();
    _cleanupResources();
    _webFiles.clear();
    _accepting.clear();
    _autoAccepting.clear();
    _completing.clear();
    _sending.clear();
    _lanAccepted.clear();
    _lanBusy.clear();
    _lanDone.clear();
    _offeredAlerted.clear();
    state = AppState(
      saveDir: state.saveDir,
      transferMode: state.transferMode,
      autoAccept: state.autoAccept,
      section: state.section, // stay on the current page after sign-out
      notifyEnabled: state.notifyEnabled,
      notifyPreview: state.notifyPreview,
    );
    unawaited(_syncUnread());
  }

  Future<void> refreshAll() async {
    final epoch = _epoch;
    try {
      await Future.wait([loadDevices(), loadTransfers()]);
      if (_disposed || epoch != _epoch) return;
      state = state.copyWith(error: null);
    } on ApiException catch (e) {
      if (_disposed || epoch != _epoch) return;
      state = state.copyWith(error: e.message);
    }
  }

  Future<void> loadDevices() async {
    final epoch = _epoch;
    final j = await _api.request('GET', '/devices');
    if (_disposed || epoch != _epoch) return;
    state = state.copyWith(devices: (j['devices'] as List).map((e) => Device.fromJson(e)).toList());
  }

  Future<void> loadTransfers() async {
    final epoch = _epoch;
    final j = await _api.request('GET', '/transfers', query: {'limit': '100'});
    if (_disposed || epoch != _epoch) return;
    final prevById = {for (final x in state.transfers) x.id: x};
    final list = <Transfer>[];
    for (final raw in j['transfers'] as List) {
      var t = Transfer.fromJson(raw);
      if (_hiddenTasks.contains(t.id)) continue;
      final prev = prevById[t.id];
      if (prev != null && _transferRank(t.status) < _transferRank(prev.status)) {
        t = prev;
      } else {
        t.bytes = prev?.bytes ?? 0;
        t.savedPath = prev?.savedPath ?? _savedPaths[t.id];
        t.startedAt = prev?.startedAt;
        t.speed = prev?.speed ?? 0;
        if (!t.active) {
          t.finishedAt = prev?.finishedAt;
          _sample.remove(t.id);
          _lastProgressEmit.remove(t.id);
          t.speed = 0;
          if (t.status == 'COMPLETED') {
            t.bytes = t.size;
            _webFiles.remove(t.id);
          }
          _active.remove(t.id)?.close();
          _clearTaskFlags(t.id);
        }
      }
      list.add(t);
    }
    state = state.copyWith(transfers: list);
    for (final t in list) {
      _reconcileTransfer(t);
    }
  }

  void goHome() {
    state = state.copyWith(section: Section.chats, selectedPeer: null, search: '', showingHome: true);
  }

  void setSection(Section s) {
    state = state.copyWith(section: s, showingHome: false);
    _readVisible();
  }
  void setSearch(String s) => state = state.copyWith(search: s);
  void clearError() => state = state.copyWith(error: null);

  Future<void> selectPeer(String id) async {
    state = state.copyWith(selectedPeer: id, section: Section.chats, showingHome: false);
    _readVisible();
    await loadHistory(id);
  }

  Future<void> loadHistory(String peer) async {
    if (_api.tokens == null) return;
    final epoch = _epoch;
    try {
      final j = await _api.request('GET', '/messages', query: {'peer_device_id': peer, 'limit': '100'});
      if (_disposed || epoch != _epoch) return;
      final server = (j['messages'] as List).map((e) => ChatMessage.fromServer(e, _self)).toList().reversed.toList();
      server.removeWhere((m) => _hiddenMsgs.contains(m.clientId));
      final byId = <String, ChatMessage>{for (final m in server) m.clientId: m};
      final oldestServer = server.isEmpty ? null : server.first.createdAt;
      final extra = <ChatMessage>[];
      for (final local in state.messages[peer] ?? const <ChatMessage>[]) {
        if (_hiddenMsgs.contains(local.clientId)) continue;
        final fromServer = byId[local.clientId];
        if (fromServer != null) {
          if (local.status == MsgStatus.delivered && fromServer.status != MsgStatus.delivered) {
            fromServer.status = MsgStatus.delivered;
          }
        } else if (local.status == MsgStatus.sending ||
            local.status == MsgStatus.failed ||
            oldestServer == null ||
            !local.createdAt.isBefore(oldestServer)) {
          // Only keep unsent local messages or concurrent WS messages within/newer than the window,
          // never older messages evicted past the 100-item history limit.
          extra.add(local);
        }
      }
      final merged = [...server, ...extra];
      if (extra.any((m) => m.status != MsgStatus.sending && m.status != MsgStatus.failed)) {
        merged.sort((a, b) => a.createdAt.compareTo(b.createdAt));
      }
      _setMsgs(peer, merged);
    } on ApiException catch (e) {
      if (_disposed || epoch != _epoch) return;
      state = state.copyWith(error: e.message);
    }
  }

  void _setMsgs(String peer, List<ChatMessage> list) => state = state.copyWith(messages: {...state.messages, peer: list});

  void _upsert(ChatMessage m) {
    final list = <ChatMessage>[...(state.messages[m.peerId] ?? const <ChatMessage>[])];
    final i = list.indexWhere((x) => x.clientId == m.clientId);
    if (i >= 0) {
      list[i] = m;
    } else {
      list.add(m);
    }
    _setMsgs(m.peerId, list);
  }

  @visibleForTesting
  void debugEvent(String type, Map<String, dynamic> data) => _onEvent(WsEvent(type, data));
  @visibleForTesting
  void debugSet(AppState s) => state = s;

  // ---- new-message alerts -------------------------------------------------------------------
  //
  // The model is iMessage / WeChat's:
  //  * the conversation on screen in a focused window never alerts (it is simply read);
  //  * anything else counts as unread: list badge, Dock / launcher / tray count, window title;
  //  * focused window, other conversation  -> a small in-app banner (no system notification);
  //  * window in the background / minimised / hidden to the tray -> a system notification, one per
  //    conversation (a newer one replaces the older), several messages in a burst become one.

  final _alerts = <String, ({int n, String title, String body, Timer timer})>{};

  bool get _viewing => ref.read(appActiveProvider) && state.section == Section.chats && state.selectedPeer != null;

  void _readVisible() {
    if (_viewing) markRead(state.selectedPeer!);
  }

  void markRead(String peerId) {
    _alerts.remove(peerId)?.timer.cancel();
    final t = ref.read(toastProvider);
    if (t != null && t.peerId == peerId) ref.read(toastProvider.notifier).dismiss();
    unawaited(ref.read(systemNotifierProvider).clear(peerId));
    if (!state.unread.containsKey(peerId)) return;
    state = state.copyWith(unread: {...state.unread}..remove(peerId));
    unawaited(_syncUnread());
  }

  Future<void> _syncUnread() async {
    await ref.read(prefsProvider).setString('unread_counts', jsonEncode(state.unread));
    await ref.read(systemNotifierProvider).setUnread(state.totalUnread);
  }

  /// Open a conversation from a notification or banner.
  Future<void> openConversation(String peerId) async {
    ref.read(toastProvider.notifier).dismiss();
    if (state.device(peerId) == null) {
      if (ref.read(sessionProvider).status != AuthStatus.loggedIn) return;
      try {
        await loadDevices();
      } catch (_) {}
      if (_disposed || state.device(peerId) == null) return;
    }
    await selectPeer(peerId);
  }

  String _alertBody(String text) {
    if (!state.notifyPreview) return '发来一条新消息';
    final one = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return one.length > 100 ? '${one.substring(0, 100)}…' : one;
  }

  void _incoming(String peerId, String text, {bool file = false}) {
    final active = ref.read(appActiveProvider);
    if (active && state.section == Section.chats && state.selectedPeer == peerId) return; // already looking at it
    state = state.copyWith(unread: {...state.unread, peerId: (state.unread[peerId] ?? 0) + 1});
    unawaited(_syncUnread());
    if (!state.notifyEnabled) return;
    final title = state.device(peerId)?.name ?? '新消息';
    final body = file && !state.notifyPreview ? '发来一个文件' : _alertBody(text);
    final prev = _alerts[peerId];
    prev?.timer.cancel();
    final n = (prev?.n ?? 0) + 1;
    _alerts[peerId] = (n: n, title: title, body: body, timer: Timer(_alertCoalesce, () => _flushAlert(peerId)));
  }

  void _clearAlerts() {
    for (final a in _alerts.values) {
      a.timer.cancel();
    }
    _alerts.clear();
  }

  void _flushAlert(String peerId) {
    final a = _alerts.remove(peerId);
    if (a == null) return;
    final unread = state.unread[peerId] ?? a.n;
    if (ref.read(appActiveProvider)) {
      ref.read(toastProvider.notifier).show(peerId, a.title, a.body, unread);
    } else {
      unawaited(ref.read(systemNotifierProvider).show(peerId: peerId, title: a.title, body: a.body, count: unread));
    }
  }

  Future<void> setNotifyEnabled(bool on) async {
    await ref.read(prefsProvider).setBool('notify_enabled', on);
    state = state.copyWith(notifyEnabled: on);
  }

  Future<void> setNotifyPreview(bool on) async {
    await ref.read(prefsProvider).setBool('notify_preview', on);
    state = state.copyWith(notifyPreview: on);
  }

  // ---- messaging --------------------------------------------------------------------------

  Future<void> sendText(String peer, String text, {String type = 'text'}) async {
    text = text.trim();
    if (text.isEmpty) return;
    final m = ChatMessage(
        clientId: newUuid(), peerId: peer, mine: true, type: type, content: text, createdAt: DateTime.now(), status: MsgStatus.sending);
    _upsert(m);
    _transmit(m);
  }

  void retry(ChatMessage m) {
    m.status = MsgStatus.sending;
    _upsert(m);
    _transmit(m); // same client_msg_id → the server de-duplicates (MSG-006)
  }

  void _transmit(ChatMessage m) {
    final ok = _rt.send('message.send', {'client_msg_id': m.clientId, 'to_device_id': m.peerId, 'type': m.type, 'content': m.content});
    if (!ok) {
      m.status = MsgStatus.failed;
      _upsert(m);
      return;
    }
    // No ack in time → failed; the user can retry safely.
    final epoch = _epoch;
    _ackTimers.remove(m.clientId)?.cancel();
    _ackTimers[m.clientId] = Timer(_ackTimeout, () {
      _ackTimers.remove(m.clientId);
      if (_disposed || epoch != _epoch) return;
      final cur = state.messages[m.peerId]?.where((x) => x.clientId == m.clientId).firstOrNull;
      if (cur != null && cur.status == MsgStatus.sending) {
        cur.status = MsgStatus.failed;
        _upsert(cur);
      }
    });
  }

  void _onEvent(WsEvent e) {
    final d = e.data;
    switch (e.type) {
      case 'presence.snapshot':
        state = state.copyWith(online: {...(d['online_device_ids'] as List? ?? []).cast<String>()});
      case 'device.online':
        state = state.copyWith(online: {...state.online, d['device_id'] as String});
        if (state.device(d['device_id']) == null) unawaited(loadDevices().then((_) {}, onError: (_) {}));
      case 'device.offline':
        state = state.copyWith(online: {...state.online}..remove(d['device_id']));
      case 'message.ack':
        final m = _find(d['client_msg_id']);
        if (m != null) {
          _ackTimers.remove(m.clientId)?.cancel();
          m.id = d['message_id'];
          if (m.status != MsgStatus.delivered) {
            m.status = d['status'] == 'delivered' ? MsgStatus.delivered : MsgStatus.serverReceived;
          }
          _upsert(m);
        }
      case 'message.delivered':
        final m = _find(d['client_msg_id']);
        if (m != null) {
          _ackTimers.remove(m.clientId)?.cancel();
          m.status = MsgStatus.delivered;
          _upsert(m);
        }
      case 'message.receive':
        final m = ChatMessage.fromServer(d, _self);
        if (_hiddenMsgs.contains(m.clientId)) return;
        final isNew = _find(m.clientId) == null;
        _upsert(m);
        _rt.send('message.delivered', {'message_id': m.id}); // stored locally → confirm delivery
        if (isNew && !m.mine) _incoming(m.peerId, m.type == 'clipboard' ? '[剪贴板] ${m.content}' : m.content);
      case 'error':
        Log.warn('ws', 'server error ${d['code']}');
        state = state.copyWith(error: d['message']?.toString());
      default:
        if (e.type.startsWith('transfer.')) _onTransferEvent(e);
    }
  }

  Future<void> deleteMessage(ChatMessage m) async {
    _ackTimers.remove(m.clientId)?.cancel();
    _hiddenMsgs.add(m.clientId);
    _setMsgs(m.peerId, [...?state.messages[m.peerId]]..removeWhere((x) => x.clientId == m.clientId));
    await _persist();
  }

  Future<void> clearConversation(String peer) async {
    for (final m in state.messages[peer] ?? const <ChatMessage>[]) {
      _ackTimers.remove(m.clientId)?.cancel();
      _hiddenMsgs.add(m.clientId);
    }
    _setMsgs(peer, []);
    await _persist();
  }

  ChatMessage? _find(String? clientId) {
    for (final l in state.messages.values) {
      for (final m in l) {
        if (m.clientId == clientId) return m;
      }
    }
    return null;
  }

  // ---- file transfers ---------------------------------------------------------------------

  final Map<String, String> _localPaths = {}; // outgoing: task id -> source path
  final Map<String, _Handle> _active = {};
  final Map<String, BrowserFile> _webFiles = {}; // browser edition: outgoing task id -> the picked file
  final Map<String, BrowserSaveTarget> _webTargets = {}; // browser edition: incoming task id -> where it is written
  final Map<String, (DateTime, int)> _sample = {}; // speed sampling per task

  Future<void> sendFile(String peer, String path) async {
    final int size;
    final String sum;
    try {
      final f = File(path);
      size = await f.length();
      sum = await sha256Hex(f.openRead());
    } on FileSystemException {
      state = state.copyWith(error: '无法读取所选文件');
      return;
    }
    final name = path.split(Platform.pathSeparator).last;
    final t = await _createTask(peer, name, size, sum);
    if (t == null) return;
    _localPaths[t.id] = path;
    unawaited(_persist());
    // If the receiver auto-accepted before POST /transfers returned, start sending now that the path is known.
    final cur = _transfer(t.id);
    if (cur != null && cur.status == 'ACCEPTED') unawaited(_startSend(cur));
  }

  Future<Transfer?> _createTask(String peer, String name, int size, String sum) async {
    try {
      final j = await _api.request('POST', '/transfers', body: {'to_device_id': peer, 'file_name': name, 'size': size, 'sha256': sum});
      return _addTransfer(Transfer.fromJson(j));
    } on ApiException catch (e) {
      Log.warn('transfer', 'create failed ${e.code}');
      state = state.copyWith(error: e.code == 'receiver_offline' ? '目标设备不在线，暂不支持离线文件' : e.message);
      return null;
    }
  }

  /// Browser edition: the digest is computed from the file in chunks (the server needs it up front), then the
  /// task is created; the bytes are uploaded when the receiver accepts.
  Future<void> sendBrowserFile(String peer, BrowserFile f) async {
    final sum = await sha256Hex(browserReadChunks(f));
    final t = await _createTask(peer, f.name, f.size, sum);
    if (t == null) return;
    _webFiles[t.id] = f;
    final cur = _transfer(t.id);
    if (cur != null && cur.status == 'ACCEPTED') unawaited(_startSend(cur));
  }

  Future<void> sendBrowserFiles(String peer, Iterable<BrowserFile> files) async {
    for (final f in files) {
      await sendBrowserFile(peer, f);
    }
  }

  /// PRD FILE-002: several files become several independent tasks.
  Future<void> sendFiles(String peer, Iterable<String> paths) async {
    for (final p in paths) {
      if (await FileSystemEntity.type(p) == FileSystemEntityType.file) await sendFile(peer, p);
    }
  }

  /// PRD FILE-006: retry creates a new task from the original source file.
  Future<void> retryTransfer(Transfer t) async {
    final web = _webFiles[t.id];
    if (web != null) return sendBrowserFile(t.receiver, web);
    final path = _localPaths[t.id];
    if (path == null || !File(path).existsSync()) {
      state = state.copyWith(error: '源文件已不存在，无法重试');
      return;
    }
    await sendFile(t.receiver, path);
  }

  bool canRetry(Transfer t) =>
      t.sender == _self && !t.active && t.status != 'COMPLETED' && (_localPaths[t.id] != null || _webFiles[t.id] != null);

  /// PRD 4.9: clearing records never deletes saved files.
  Future<void> clearFinishedTransfers() async {
    final done = state.transfers.where((t) => !t.active).toList();
    for (final t in done) {
      _hiddenTasks.add(t.id);
      _webFiles.remove(t.id);
    }
    state = state.copyWith(transfers: state.transfers.where((t) => t.active).toList());
    await _persist();
  }

  Future<void> removeTransferRecord(Transfer t) async {
    if (t.active) return;
    _hiddenTasks.add(t.id);
    _webFiles.remove(t.id);
    state = state.copyWith(transfers: state.transfers.where((x) => x.id != t.id).toList());
    await _persist();
  }

  /// The local file behind a task: the source for files I sent, the saved copy for files I received.
  String? fileOf(Transfer t) => t.sender == _self ? _localPaths[t.id] : t.savedPath;

  bool get canOpenFiles => !kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux);

  Future<String?> _existing(Transfer t) async {
    final path = fileOf(t);
    if (path == null || !File(path).existsSync()) {
      state = state.copyWith(error: '文件已被移动或删除');
      return null;
    }
    return path;
  }

  /// Open with the default application. PRD 4.6: only ever on an explicit user action.
  Future<void> openFile(Transfer t) async {
    final path = await _existing(t);
    if (path == null) return;
    try {
      if (Platform.isWindows) {
        // Use ShellExecute via Uri.file rather than cmd /c start to prevent shell metacharacter injection.
        final ok = await launchUrl(Uri.file(path), mode: LaunchMode.externalApplication);
        if (!ok) state = state.copyWith(error: '无法打开文件');
      } else if (Platform.isMacOS) {
        final r = await Process.run('open', [path]);
        if (r.exitCode != 0) state = state.copyWith(error: '无法打开文件');
      } else {
        final r = await Process.run('xdg-open', [path]);
        if (r.exitCode != 0) state = state.copyWith(error: '无法打开文件');
      }
    } catch (_) {
      state = state.copyWith(error: '无法打开文件');
    }
  }

  /// Show the file in the system file manager.
  Future<void> revealFile(Transfer t) async {
    final path = await _existing(t);
    if (path != null) await _reveal(path);
  }

  Future<void> revealPath(String path) => _reveal(path);

  Future<void> _reveal(String path) async {
    try {
      if (Platform.isMacOS) {
        await Process.run('open', ['-R', path]);
      } else if (Platform.isWindows) {
        await Process.run('explorer', ['/select,', path]);
      } else {
        await Process.run('xdg-open', [File(path).parent.path]);
      }
    } catch (_) {}
  }

  static int _transferRank(String status) => switch (status) {
        'CREATED' => 0,
        'WAITING_ACCEPT' => 1,
        'ACCEPTED' => 2,
        'TRANSFERRING' => 3,
        'VERIFYING' => 4,
        _ => 5, // COMPLETED / REJECTED / CANCELLED / FAILED / EXPIRED
      };

  void _clearTaskFlags(String id) {
    _accepting.remove(id);
    _autoAccepting.remove(id);
    _completing.remove(id);
    _lanAccepted.remove(id);
    _lanBusy.remove(id);
    _lanDone.remove(id);
    _offeredAlerted.remove(id);
    _fallbackTimers.remove(id)?.cancel();
    _lastProgressEmit.remove(id);
  }

  Transfer _addTransfer(Transfer t) {
    final prev = _transfer(t.id);
    // Never let an older HTTP response (e.g. POST /transfers returning WAITING_ACCEPT) overwrite a newer WS state.
    if (prev != null && _transferRank(t.status) < _transferRank(prev.status)) return prev;
    t.bytes = prev?.bytes ?? 0;
    t.savedPath = prev?.savedPath ?? _savedPaths[t.id];
    t.startedAt = prev?.startedAt;
    t.speed = prev?.speed ?? 0;
    if (!t.active) {
      t.finishedAt = prev?.finishedAt ?? DateTime.now();
      _sample.remove(t.id);
      t.speed = 0;
      if (t.status == 'COMPLETED') {
        t.bytes = t.size;
        _webFiles.remove(t.id);
      }
      _clearTaskFlags(t.id);
    }
    final next = [...state.transfers];
    final i = next.indexWhere((x) => x.id == t.id);
    if (i >= 0) {
      next[i] = t;
    } else {
      next.insert(0, t);
    }
    state = state.copyWith(transfers: next);
    return t;
  }

  Transfer? _transfer(String id) => state.transfers.where((t) => t.id == id).firstOrNull;

  /// Shared by relay progress events and direct-session progress; throttled to avoid rebuild storms.
  void _applyProgress(String id, int b) {
    final t = _transfer(id);
    if (t == null) return;
    final now = DateTime.now();
    final last = _sample[id];
    t.startedAt ??= now;
    final becameTransferring = t.status == 'ACCEPTED';
    if (becameTransferring) t.status = 'TRANSFERRING';
    if (last != null) {
      final dt = now.difference(last.$1).inMilliseconds / 1000;
      if (dt > 0.2) {
        final inst = (b - last.$2) / dt;
        t.speed = t.speed == 0 ? inst : t.speed * 0.6 + inst * 0.4;
        _sample[id] = (now, b);
      }
    } else {
      _sample[id] = (now, b);
    }
    t.bytes = b;
    final lastEmit = _lastProgressEmit[id];
    if (becameTransferring ||
        b == 0 ||
        b >= t.size ||
        lastEmit == null ||
        now.difference(lastEmit).inMilliseconds >= 100) {
      _lastProgressEmit[id] = now;
      state = state.copyWith(transfers: [...state.transfers]);
    }
  }

  void _onTransferEvent(WsEvent e) {
    final d = e.data;
    if (e.type == 'transfer.progress') {
      _applyProgress(d['id'], (d['bytes'] as num).toInt());
      return;
    }
    if (d['id'] == null) return;
    final prev = _transfer(d['id'] as String);
    final t = _addTransfer(Transfer.fromJson(d));
    if (e.type == 'transfer.offer' && t.receiver == _self && !_hiddenTasks.contains(t.id) && t.status == 'WAITING_ACCEPT') {
      // A browser can only save a file the user has just agreed to (the save dialog needs their click).
      if (state.autoAccept && !kIsWeb) {
        // Received on its own; the conversation is told when the file has arrived.
        unawaited(_autoAccept(t));
      } else if (_offeredAlerted.add(t.id)) {
        _incoming(t.sender, '想发送文件：${t.fileName}（${fmtBytes(t.size)}）', file: true);
      }
    }
    if (e.type == 'transfer.complete' && t.receiver == _self && prev?.status != 'COMPLETED' && !_hiddenTasks.contains(t.id) && state.autoAccept) {
      _incoming(t.sender, '[文件] ${t.fileName}', file: true);
    }
    if (e.type == 'transfer.accept' && t.sender == _self && t.status == 'ACCEPTED') unawaited(_startSend(t));
    if (!t.active) _active.remove(t.id)?.close();
  }

  /// Recovers transfers whose WebSocket event (transfer.offer / transfer.accept) was missed during a
  /// disconnect or half-open connection, once loadTransfers() pulls the authoritative server state.
  void _reconcileTransfer(Transfer t) {
    if (_hiddenTasks.contains(t.id)) return;
    if (t.receiver == _self && t.active && _savedPaths.containsKey(t.id)) {
      // Verified copy is already on disk (relay VERIFYING or LAN ACCEPTED/TRANSFERRING): retry completion only.
      _lanDone.add(t.id);
      unawaited(_completeWithRetry(t.id, lan: t.status != 'VERIFYING'));
      return;
    }
    if (t.status == 'WAITING_ACCEPT' && t.receiver == _self) {
      if (state.autoAccept && !kIsWeb) {
        unawaited(_autoAccept(t));
      } else if (_offeredAlerted.add(t.id)) {
        _incoming(t.sender, '想发送文件：${t.fileName}（${fmtBytes(t.size)}）', file: true);
      }
      return;
    }
    if (t.status == 'ACCEPTED') {
      if (t.receiver == _self && !kIsWeb) {
        _lanAccepted.add(t.id);
        if (state.transferMode != 'lan' && !_lanBusy.contains(t.id) && !_lanDone.contains(t.id) && !_active.containsKey(t.id)) {
          unawaited(_download(t));
        }
      } else if (t.sender == _self) {
        unawaited(_startSend(t));
      }
    }
  }

  final Set<String> _accepting = {};
  final Set<String> _autoAccepting = {};
  final Set<String> _completing = {};
  final Set<String> _sending = {};
  final Set<String> _offeredAlerted = {};
  int _epoch = 0;
  bool _disposed = false;

  Future<void> _autoAccept(Transfer t) async {
    if (!state.autoAccept || kIsWeb || t.receiver != _self || _hiddenTasks.contains(t.id)) return;
    if (_accepting.contains(t.id) || !_autoAccepting.add(t.id)) return;
    final epoch = _epoch;
    try {
      for (var attempt = 0; attempt <= _autoAcceptRetries; attempt++) {
        if (_disposed || epoch != _epoch || !state.autoAccept) return;
        final cur = _transfer(t.id);
        if (cur == null || cur.status != 'WAITING_ACCEPT') return;
        try {
          await _acceptCore(cur);
          return;
        } on ApiException catch (e) {
          if (e.status >= 400 && e.status < 500) {
            Log.warn('transfer', 'auto-accept stopped status=${e.status} code=${e.code}');
            return;
          }
          Log.warn('transfer', 'auto-accept attempt ${attempt + 1} failed: ${e.code}');
        } catch (e) {
          Log.warn('transfer', 'auto-accept attempt ${attempt + 1} failed: ${e.runtimeType}');
        }
        if (attempt < _autoAcceptRetries) {
          await Future<void>.delayed(_autoAcceptRetryDelay * (attempt + 1));
        }
      }
      if (_disposed || epoch != _epoch) return;
      final cur = _transfer(t.id);
      if (cur != null && cur.status == 'WAITING_ACCEPT' && _offeredAlerted.add(cur.id)) {
        _incoming(cur.sender, '想发送文件：${cur.fileName}（${fmtBytes(cur.size)}）', file: true);
      }
    } finally {
      _autoAccepting.remove(t.id);
    }
  }

  Future<void> accept(Transfer t) async {
    try {
      await _acceptCore(t);
    } on ApiException catch (e) {
      if (!_disposed) state = state.copyWith(error: e.message);
    }
  }

  Future<void> _acceptCore(Transfer t) async {
    if (!_accepting.add(t.id)) return; // already accepted (e.g. automatically)
    if (kIsWeb) {
      // Ask where to save first: the browser only allows the dialog right after the user's click.
      try {
        final target = await browserOpenSaveTarget(t.fileName, t.size);
        if (target == null) {
          _accepting.remove(t.id);
          return; // dismissed: stay undecided, the offer is still there
        }
        _webTargets[t.id] = target;
      } on StateError {
        _accepting.remove(t.id);
        state = state.copyWith(error: '这个浏览器一次最多接收 1 GB 的文件；请改用 Chrome / Edge，或使用客户端');
        return;
      }
    }
    _lanAccepted.add(t.id); // before the request: the sender may connect the moment it hears of the accept
    Transfer accepted = t;
    try {
      final j = await _api.request('POST', '/transfers/${t.id}/accept');
      if (j is Map<String, dynamic>) accepted = _addTransfer(Transfer.fromJson(j));
    } catch (_) {
      _lanAccepted.remove(t.id);
      _accepting.remove(t.id);
      await _webTargets.remove(t.id)?.abort();
      rethrow;
    }
    if (kIsWeb) {
      unawaited(_downloadWeb(accepted));
      return;
    }
    // Pull through the relay right away; if the sender reaches us directly, that request is dropped.
    if (state.transferMode != 'lan') unawaited(_download(accepted));
  }

  /// Sender: same-network direct first (with resume), relay as the fallback (PRD 4.7).
  Future<void> _startSend(Transfer t) async {
    if (_webFiles.containsKey(t.id)) {
      if (!_sending.add(t.id)) return;
      try {
        await _uploadWeb(t);
      } finally {
        _sending.remove(t.id);
      }
      return;
    }
    final path = _localPaths[t.id];
    if (path == null) return; // sendFile may still be awaiting POST /transfers; it triggers _startSend once stored
    if (!_sending.add(t.id)) return;
    try {
      if (!await File(path).exists()) {
        if (!_disposed) state = state.copyWith(error: '源文件已不存在，传输已取消');
        await cancel(t);
        return;
      }
      final mode = state.transferMode;
      if (mode != 'relay' && t.lanSecret.isNotEmpty && t.lanAddrs.isNotEmpty && t.lanPort > 0) {
        for (var attempt = 0; attempt < 3; attempt++) {
          final out = await lanSend(
            addrs: t.lanAddrs,
            port: t.lanPort,
            taskId: t.id,
            secret: hexToBytes(t.lanSecret),
            file: File(path),
            onProgress: (b) => _applyProgress(t.id, b),
            cancelled: () => _disposed || !(_transfer(t.id)?.active ?? false),
          );
          if (out == LanSendOutcome.ok) {
            Log.info('lan', 'sent directly');
            return; // the receiver completes the task with the server
          }
          if (_disposed || !(_transfer(t.id)?.active ?? false)) return; // cancelled meanwhile
          if (out == LanSendOutcome.rejected || out == LanSendOutcome.unreachable) break;
          await Future<void>.delayed(_lanRetryDelay);
        }
        if (mode == 'lan') {
          if (!_disposed) state = state.copyWith(error: '局域网直连失败（当前设置为仅局域网）');
          await cancel(t);
          return;
        }
        Log.info('lan', 'direct path unavailable, using relay');
      } else if (mode == 'lan') {
        if (!_disposed) state = state.copyWith(error: '对方设备不在同一局域网，无法直连（当前设置为仅局域网）');
        await cancel(t);
        return;
      }
      await _upload(t);
    } finally {
      _sending.remove(t.id);
    }
  }

  Future<void> reject(Transfer t) async {
    try {
      await _api.request('POST', '/transfers/${t.id}/reject');
    } on ApiException catch (e) {
      if (!_disposed) state = state.copyWith(error: e.message);
    }
  }

  Future<void> cancel(Transfer t) async {
    _active.remove(t.id)?.close();
    try {
      await _api.request('POST', '/transfers/${t.id}/cancel');
    } on ApiException catch (_) {}
  }

  Future<void> _upload(Transfer t) async {
    final path = _localPaths[t.id];
    if (path == null || _active.containsKey(t.id)) return;
    _Handle? handle;
    try {
      final res = await relayUpload(_api, t, path, (cancel) {
        handle = _Handle(cancel);
        _active[t.id] = handle!;
      });
      if (res == RelayUploadStatus.fileError) {
        if (!_disposed) state = state.copyWith(error: '源文件无法读取，传输已取消');
        await cancel(t);
      }
    } finally {
      if (handle != null && identical(_active[t.id], handle)) _active.remove(t.id);
    }
  }

  Future<void> _download(Transfer t) async {
    if (!t.active || _lanBusy.contains(t.id) || _lanDone.contains(t.id) || _active.containsKey(t.id)) return;
    _Handle? handle;
    try {
      final r = await relayDownload(_api, t, Directory(state.saveDir), (cancel) {
        handle = _Handle(cancel);
        _active[t.id] = handle!;
      });
      if (r.status == DownloadStatus.saved) {
        _savedPaths[t.id] = r.path!;
        _transfer(t.id)?.savedPath = r.path;
        unawaited(_persist());
      }
      await _finishDownload(t, r);
    } finally {
      if (handle != null && identical(_active[t.id], handle)) _active.remove(t.id);
    }
  }

  Future<void> _uploadWeb(Transfer t) async {
    final f = _webFiles[t.id];
    if (f == null) return;
    _Handle? handle;
    try {
      await webUpload(_api, t, f, (cancel) {
        handle = _Handle(cancel);
        _active[t.id] = handle!;
      });
    } finally {
      if (handle != null && identical(_active[t.id], handle)) _active.remove(t.id);
    }
  }

  Future<void> _downloadWeb(Transfer t) async {
    final target = _webTargets.remove(t.id);
    if (target == null) return;
    _Handle? handle;
    try {
      await _finishDownload(
        t,
        await webDownload(_api, t, target, (cancel) {
          handle = _Handle(cancel);
          _active[t.id] = handle!;
        }),
      );
    } finally {
      if (handle != null && identical(_active[t.id], handle)) _active.remove(t.id);
    }
  }

  Future<bool> _completeWithRetry(String id, {bool lan = false}) async {
    if (!_completing.add(id)) return false;
    final epoch = _epoch;
    try {
      for (var attempt = 0; attempt < 3; attempt++) {
        if (_disposed || epoch != _epoch) return false;
        try {
          final j = await _api.request('POST', '/transfers/$id/complete', body: lan ? {'via': 'lan'} : null);
          if (!_disposed && epoch == _epoch && j is Map<String, dynamic>) {
            _addTransfer(Transfer.fromJson(j));
          }
          return true;
        } on ApiException catch (e) {
          if (e.status >= 400 && e.status < 500) {
            Log.warn('transfer', 'complete stopped status=${e.status} code=${e.code}');
            return false;
          }
          Log.warn('transfer', 'complete attempt ${attempt + 1} failed: ${e.code}');
        } catch (e) {
          Log.warn('transfer', 'complete attempt ${attempt + 1} failed: ${e.runtimeType}');
        }
        if (attempt < 2) {
          await Future<void>.delayed(Duration(seconds: attempt + 1));
        }
      }
      return false;
    } finally {
      _completing.remove(id);
    }
  }

  /// Tells the server how a download ended: complete on success, FAILED with a reason when it was our
  /// fault; an abort (cancelled / connection lost) is left to the server's own state machine.
  Future<void> _finishDownload(Transfer t, DownloadOutcome r) async {
    switch (r.status) {
      case DownloadStatus.saved:
        await _completeWithRetry(t.id);
      case DownloadStatus.checksumMismatch:
        Log.warn('transfer', 'checksum mismatch ${t.id}');
        await _fail(t, 'checksum mismatch');
      case DownloadStatus.diskFull:
        await _fail(t, 'disk full');
      case DownloadStatus.writeError:
        await _fail(t, 'write error');
      case DownloadStatus.aborted:
        break;
    }
  }

  Future<void> _fail(Transfer t, String reason) async {
    try {
      await _api.request('POST', '/transfers/${t.id}/fail', body: {'reason': reason});
    } on ApiException catch (_) {}
  }

  Future<void> setSaveDir(String dir) async {
    await ref.read(prefsProvider).setString('save_dir', dir);
    state = state.copyWith(saveDir: dir);
  }

  // ---- devices ----------------------------------------------------------------------------

  Future<void> renameDevice(String id, String name) async {
    await _api.request('PATCH', '/devices/$id', body: {'name': name});
    await loadDevices();
  }

  Future<void> removeDevice(String id) async {
    await _api.request('DELETE', '/devices/$id');
    if (state.selectedPeer == id) state = state.copyWith(selectedPeer: null);
    await loadDevices();
  }
}

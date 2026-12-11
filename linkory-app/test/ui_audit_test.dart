import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkory_app/app/app.dart';
import 'package:linkory_app/core/local_network.dart';
import 'package:linkory_app/core/log.dart';
import 'package:linkory_app/core/models.dart';
import 'package:linkory_app/core/secrets.dart';
import 'package:linkory_app/core/session.dart';
import 'package:linkory_app/core/store.dart';
import 'package:linkory_app/core/updater.dart';
import 'package:linkory_app/features/settings/settings_view.dart';
import 'package:linkory_app/shared/format.dart';
import 'package:linkory_app/shared/widgets.dart';
import 'package:linkory_app/theme/tokens.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support.dart';

class _TrackingFakeStore extends FakeStore {
  _TrackingFakeStore(super.initial);
  final deleted = <String>[];
  @override
  Future<void> deleteMessage(ChatMessage m) async {
    deleted.add(m.clientId);
  }
}

void main() {
  setUpAll(loadTestFonts);

  testWidgets('hidden hover tools in MessageBubble ignore pointer taps when not hovered', (t) async {
    t.view.physicalSize = const Size(1200, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    final st = fixtureState();
    final fake = _TrackingFakeStore(st);
    SharedPreferences.setMockInitialValues({'device_id': 'mac', 'username': 'hongmw'});
    final prefs = await SharedPreferences.getInstance();
    await t.pumpWidget(ProviderScope(
      overrides: [
        prefsProvider.overrideWithValue(prefs),
        localIpAddressesProvider.overrideWith((_) async => ['192.168.1.23']),
        secretsProvider.overrideWithValue(Secrets.memory({'access': 'a', 'refresh': 'r'})),
        storeProvider.overrideWith(() => fake),
        updateProvider.overrideWith(() => FakeUpdate()),
      ],
      child: const LinkoryApp(),
    ));
    await t.pump(const Duration(milliseconds: 300));

    // Tap the invisible trash button next to a non-hovered message.
    final trash = find.byTooltip('删除本地记录').first;
    await t.tap(trash, warnIfMissed: false);
    await t.pump();
    expect(fake.deleted, isEmpty, reason: 'invisible hover tools must not delete messages when tapped');
  });

  testWidgets('narrow settings views (general, transfer, update) render without RenderFlex overflow', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    final st = fixtureState(section: Section.settings);
    await t.pumpWidget(ProviderScope(
      overrides: await overrides(st),
      child: const LinkoryApp(),
    ));
    await t.pump(const Duration(milliseconds: 300));

    for (final label in ['通用设置', '网络传输', '软件更新']) {
      await t.tap(find.text(label));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull, reason: '$label overflowed on 390px viewport');
      await t.tap(find.byTooltip('返回'));
      await t.pumpAndSettle();
    }
  });

  testWidgets('LSelect falls back gracefully when value is not in options', (t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: const Scaffold(
        body: SizedBox(
          width: 240,
          child: LSelect<String>(
            value: 'missing',
            options: [
              LSelectOption('a', 'Option A'),
              LSelectOption('b', 'Option B'),
            ],
          ),
        ),
      ),
    ));
    expect(find.text('Option A'), findsOneWidget);
  });

  testWidgets('goHome clears the visible device search field text', (t) async {
    t.view.physicalSize = const Size(1200, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    final st = fixtureState();
    await t.pumpWidget(ProviderScope(
      overrides: await overrides(st),
      child: const LinkoryApp(),
    ));
    await t.pumpAndSettle();

    final searchField = find.widgetWithText(TextField, '搜索设备');
    await t.enterText(searchField, 'Pixel');
    await t.pump();
    expect(t.widget<TextField>(searchField).controller?.text, 'Pixel');

    await t.tap(find.byTooltip('返回首页'));
    await t.pumpAndSettle();
    expect(t.widget<TextField>(searchField).controller?.text, isEmpty);
  });

  testWidgets('narrow MessageToast tap pushes the ChatView detail page', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    final st = fixtureState(peer: null);
    await t.pumpWidget(ProviderScope(
      overrides: await overrides(st),
      child: const LinkoryApp(),
    ));
    await t.pumpAndSettle();

    final c = ProviderScope.containerOf(t.element(find.byType(LinkoryApp)));
    c.read(toastProvider.notifier).show('phone', 'Pixel 9', '窄屏点通知进会话', 1);
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('窄屏点通知进会话'), findsOneWidget);

    await t.tap(find.text('窄屏点通知进会话'));
    await t.pump();
    // Second rapid tap during the 150ms fade-out must not push a duplicate DetailPage.
    if (find.text('窄屏点通知进会话').evaluate().isNotEmpty) {
      await t.tap(find.text('窄屏点通知进会话'), warnIfMissed: false);
    }
    await t.pumpAndSettle();
    expect(find.byTooltip('发送剪贴板文本'), findsOneWidget, reason: 'narrow tap on toast must open ChatView');
    // One back tap must return straight to the root list, proving only one DetailPage was pushed.
    await t.tap(find.byTooltip('返回'));
    await t.pumpAndSettle();
    expect(find.text('会话'), findsOneWidget);
    c.read(toastProvider.notifier).dismiss();
    await t.pump(const Duration(seconds: 6));
  });

  testWidgets('PageHeader keeps action buttons outside DragArea', (t) async {
    await t.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(
        body: PageHeader(
          title: '测试标题',
          actions: [
            LIconButton(icon: LucideIcons.refreshCw, tooltip: '刷新测试', onPressed: () {}),
          ],
        ),
      ),
    ));
    final drag = find.byType(DragArea);
    final refreshBtn = find.byTooltip('刷新测试');
    expect(drag, findsOneWidget);
    expect(find.descendant(of: drag, matching: refreshBtn), findsNothing);
  });

  testWidgets('guest TransfersView disables refresh button instead of throwing', (t) async {
    t.view.physicalSize = const Size(1200, 780);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);

    await t.pumpWidget(ProviderScope(
      overrides: await overrides(const AppState(section: Section.transfers), auth: AuthStatus.loggedOut),
      child: const LinkoryApp(),
    ));
    await t.pumpAndSettle();
    final btn = t.widget<LIconButton>(find.ancestor(of: find.byIcon(LucideIcons.refreshCw), matching: find.byType(LIconButton)));
    expect(btn.onPressed, isNull);
  });

  test('fmtListTime and fmtDaySeparator compute calendar day difference accurately', () {
    // 23-hour elapsed across a calendar day boundary (like DST spring-forward) must still be "昨天".
    final now = DateTime.utc(2026, 3, 9, 0, 30);
    final yesterday = DateTime.utc(2026, 3, 8, 1, 30);
    expect(fmtListTime(yesterday, now), '昨天');
    expect(fmtDaySeparator(yesterday, now), '昨天 01:30');
  });

  test('Log rotates during runtime flush when exceeding max size', () async {
    final dir = await Directory.systemTemp.createTemp('linkory_log_rot');
    addTearDown(() => dir.delete(recursive: true));
    final logFile = File('${dir.path}/linkory.log');
    Log.setFileForTest(logFile, maxBytes: 128);
    addTearDown(Log.resetForTest);

    for (var i = 0; i < 10; i++) {
      Log.info('test', 'line-$i-0123456789abcdef0123456789abcdef');
    }
    Log.flush();
    Log.info('test', 'after-rotate');
    Log.flush();

    expect(File('${logFile.path}.1').existsSync(), isTrue);
    expect(logFile.lengthSync(), lessThan(128));
  });

  test('pickedDirectoryPath normalizes file URIs and rejects Android content URIs', () {
    expect(pickedDirectoryPath(null), isNull);
    expect(
      pickedDirectoryPath(Uri.directory('/Users/me/下载 文件夹', windows: false), windows: false),
      '/Users/me/下载 文件夹',
    );
    expect(
      pickedDirectoryPath(Uri.directory('/', windows: false), windows: false),
      '/',
    );
    expect(
      pickedDirectoryPath(Uri.directory(r'C:\Users\me\Downloads', windows: true), windows: true),
      r'C:\Users\me\Downloads',
    );
    expect(
      pickedDirectoryPath(Uri.directory(r'C:\', windows: true), windows: true),
      r'C:\',
    );
    expect(
      pickedDirectoryPath(Uri.parse('content://com.android.externalstorage.documents/tree/primary%3ADocuments')),
      isNull,
    );
  });
}

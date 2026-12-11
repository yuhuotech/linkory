import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../core/store.dart';
import '../../shared/widgets.dart';
import '../../theme/tokens.dart';
import '../chat/chat_view.dart';
import 'shell.dart';

/// Unread count pill (orange, 99+ cap) used on conversation rows.
class UnreadBadge extends StatelessWidget {
  const UnreadBadge(this.count, {super.key});
  final int count;
  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Container(
      constraints: const BoxConstraints(minWidth: 18),
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      alignment: Alignment.center,
      decoration: BoxDecoration(color: c.action, borderRadius: BorderRadius.circular(9)),
      child: Text(count > 99 ? '99+' : '$count', style: Type.badge.copyWith(color: c.actionFg, height: 1)),
    );
  }
}

/// Banner for a message that arrives while the window is in front but another conversation is open
/// (no system notification in that case, like WeChat). Click to open the conversation.
class MessageToast extends ConsumerStatefulWidget {
  const MessageToast({super.key});
  @override
  ConsumerState<MessageToast> createState() => _MessageToastState();
}

class _MessageToastState extends ConsumerState<MessageToast> {
  int? _openedToastId;

  Future<void> _open(Toast t) async {
    if (_openedToastId == t.id) return; // ignore extra taps during the 150ms fade-out
    _openedToastId = t.id;
    await ref.read(storeProvider.notifier).openConversation(t.peerId);
    if (!mounted || !isNarrow(context)) return;
    if (ref.read(storeProvider).device(t.peerId) == null) return;
    final nav = Navigator.of(context);
    nav.popUntil((r) => r.isFirst);
    nav.push(
      MaterialPageRoute<void>(
        builder: (_) => DetailPage(child: ChatView(key: ValueKey(t.peerId), peerId: t.peerId)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = ref.watch(toastProvider);
    final c = context.c;
    final peer = t == null ? null : ref.watch(storeProvider.select((s) => s.device(t.peerId)));
    return AnimatedSwitcher(
      duration: Motion.normal,
      switchInCurve: Curves.easeOut,
      transitionBuilder: (child, a) => FadeTransition(
        opacity: a,
        child: SlideTransition(position: Tween(begin: const Offset(0.08, 0), end: Offset.zero).animate(a), child: child),
      ),
      child: t == null
          ? const SizedBox.shrink(key: ValueKey('none'))
          : MouseRegion(
              key: ValueKey(t.id),
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => _open(t),
                child: Container(
                  width: 320,
                  padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                  decoration: BoxDecoration(
                    color: c.bgCard,
                    borderRadius: BorderRadius.circular(Radii.panel),
                    border: Border.all(color: c.border),
                    boxShadow: c.shadowMd,
                  ),
                  child: Row(children: [
                    DeviceGlyph(type: peer?.type ?? 'windows', size: 32),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                        Row(children: [
                          Expanded(child: Text(t.title, style: Type.strong.copyWith(color: c.text1), overflow: TextOverflow.ellipsis)),
                          if (t.count > 1) UnreadBadge(t.count),
                        ]),
                        const SizedBox(height: 2),
                        Text(t.body, style: Type.caption.copyWith(color: c.text2), maxLines: 2, overflow: TextOverflow.ellipsis),
                      ]),
                    ),
                    LIconButton(icon: LucideIcons.x, tooltip: '忽略', size: 24, iconSize: 14, onPressed: ref.read(toastProvider.notifier).dismiss),
                  ]),
                ),
              ),
            ),
    );
  }
}

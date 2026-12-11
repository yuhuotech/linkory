import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../core/api.dart';
import '../../core/session.dart';
import '../../core/store.dart';
import '../../shared/widgets.dart';
import '../../theme/tokens.dart';
import '../guest/guest.dart';
import 'transfer_card.dart';

enum TransferFilter { all, active, done, failed }

class TransferFilterNotifier extends Notifier<TransferFilter> {
  @override
  TransferFilter build() => TransferFilter.all;
  void set(TransferFilter f) => state = f;
}

final transferFilterProvider = NotifierProvider<TransferFilterNotifier, TransferFilter>(TransferFilterNotifier.new);

extension TransferFilterX on TransferFilter {
  String get label => switch (this) {
        TransferFilter.all => '全部任务',
        TransferFilter.active => '进行中',
        TransferFilter.done => '已完成',
        TransferFilter.failed => '失败 / 取消',
      };
  IconData get icon => switch (this) {
        TransferFilter.all => LucideIcons.arrowLeftRight,
        TransferFilter.active => LucideIcons.loader,
        TransferFilter.done => LucideIcons.circleCheck,
        TransferFilter.failed => LucideIcons.circleX,
      };
}

class TransfersView extends ConsumerWidget {
  const TransfersView({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.c;
    final f = ref.watch(transferFilterProvider);
    final all = ref.watch(storeProvider).transfers;
    final guest = ref.watch(isGuestProvider);
    final list = all.where((t) => switch (f) {
          TransferFilter.all => true,
          TransferFilter.active => t.active,
          TransferFilter.done => t.status == 'COMPLETED',
          TransferFilter.failed => !t.active && t.status != 'COMPLETED',
        }).toList();
    return Column(children: [
      PageHeader(title: '传输中心', subtitle: f.label, actions: [
        LButton(
            label: '清除记录',
            compact: true,
            icon: LucideIcons.trash2,
            onPressed: all.any((t) => !t.active) ? () => ref.read(storeProvider.notifier).clearFinishedTransfers() : null),
        LIconButton(
          icon: LucideIcons.refreshCw,
          tooltip: guest ? '登录后可刷新' : '刷新',
          onPressed: guest
              ? null
              : () async {
                  try {
                    await ref.read(storeProvider.notifier).loadTransfers();
                  } on ApiException catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context)
                        ..clearSnackBars()
                        ..showSnackBar(SnackBar(
                          content: Text(e.message),
                          behavior: SnackBarBehavior.floating,
                          width: MediaQuery.sizeOf(context).width < 400 ? null : 360,
                        ));
                    }
                  }
                },
        ),
      ]),
      if (guest) const GuestBanner(),
      if (isNarrow(context))
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          child: Row(children: [
            for (final x in TransferFilter.values) ...[
              LButton(
                  label: x.label,
                  compact: true,
                  variant: x == f ? BtnVariant.solid : BtnVariant.neutral,
                  onPressed: () => ref.read(transferFilterProvider.notifier).set(x)),
              const SizedBox(width: 6),
            ],
          ]),
        ),
      Expanded(
        child: list.isEmpty
            ? (guest
                ? const GuestEmpty(icon: LucideIcons.arrowLeftRight, title: '这里会显示所有传输任务', message: '登录后可向其他设备发送文件：进度、速度、重试都在这里；\n同一局域网内会自动直连。')
                : Center(child: Text('暂无传输任务', style: Type.body.copyWith(color: c.text3))))
            : ListView.separated(
                padding: const EdgeInsets.all(24),
                itemCount: list.length,
                separatorBuilder: (_, _) => const SizedBox(height: 10),
                itemBuilder: (_, i) => TransferCard(task: list[i], showPeer: true),
              ),
      ),
    ]);
  }
}

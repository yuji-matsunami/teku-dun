import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderException;

import '../data/local/app_database.dart';
import '../providers/app_providers.dart';
import '../sync/event_resend_service.dart';

/// A screen for trying the event queue by hand on a device: it shows how many
/// events are in each state and the latest rows, queues made-up events, sends
/// what is waiting right away, and puts rejected events back to pending.
///
/// It exists to check the queue before real sensor collection does, so the
/// events it makes are not real readings (see `SyntheticWalkGenerator`).
class EventQueuePage extends ConsumerStatefulWidget {
  const EventQueuePage({super.key});

  @override
  ConsumerState<EventQueuePage> createState() => _EventQueuePageState();
}

/// What an action left on the screen: a message, and whether it reports an
/// error.
typedef _Result = ({String text, bool isError});

class _EventQueuePageState extends ConsumerState<EventQueuePage> {
  /// Whether an action is under way. The buttons are off until it is done.
  var _busy = false;

  /// What the latest action did, or why it failed.
  _Result? _result;

  Future<void> _enqueueWalk() {
    return _run(() async {
      final walk = await ref.read(syntheticWalkGeneratorProvider).enqueueWalk();
      return 'セッション 1 件、位置 ${walk.locationCount} 件、'
          '歩数 ${walk.stepsCount} 件を未送信として追加しました。\n'
          'セッション ID: ${walk.sessionId}';
    });
  }

  Future<void> _resendNow() {
    return _run(() async {
      final report = await ref.read(eventResendSchedulerProvider).resendNow();
      return _describeReport(report);
    });
  }

  Future<void> _requeueRejected() {
    return _run(() async {
      final count = await ref
          .read(eventQueueRepositoryProvider)
          .requeueRejected();
      return 'rejected の $count 件を未送信に戻しました。';
    });
  }

  /// Runs [action] with the buttons off, and shows what it returns or why it
  /// failed.
  Future<void> _run(Future<String> Function() action) async {
    setState(() => _busy = true);
    _Result result;
    try {
      result = (text: await action(), isError: false);
    } catch (error) {
      // A provider that failed to build, for example the scheduler with an
      // invalid API base URL, wraps its error; the cause is what matters here.
      final cause = error is ProviderException ? error.exception : error;
      result = (text: '失敗しました: $cause', isError: true);
    }
    // The page may have been closed while the action was running.
    if (!mounted) return;
    setState(() {
      _busy = false;
      _result = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return Scaffold(
      appBar: AppBar(title: const Text('イベントキュー')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const Text(
                '端末内のキューにあるイベントを確認する画面です。'
                'ここで作るイベントは合成データで、実際のセンサーの値ではありません。',
              ),
              const SizedBox(height: 16),
              const _Section(title: 'キューの状態', child: _StatusCounts()),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('queue-enqueue-button'),
                    onPressed: _busy ? null : _enqueueWalk,
                    icon: const Icon(Icons.add),
                    label: const Text('合成イベントを作成'),
                  ),
                  FilledButton.tonalIcon(
                    key: const ValueKey('queue-resend-button'),
                    onPressed: _busy ? null : _resendNow,
                    icon: const Icon(Icons.sync),
                    label: const Text('今すぐ再送'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('queue-requeue-button'),
                    onPressed: _busy ? null : _requeueRejected,
                    icon: const Icon(Icons.restore),
                    label: const Text('rejected を再キュー'),
                  ),
                ],
              ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.only(top: 12),
                  child: LinearProgressIndicator(),
                ),
              if (result != null)
                Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: SelectableText(
                    result.text,
                    key: const ValueKey('queue-result'),
                    style: result.isError
                        ? TextStyle(color: Theme.of(context).colorScheme.error)
                        : null,
                  ),
                ),
              const SizedBox(height: 16),
              const _Section(
                title: '最近のイベント（作成・送信の新しい順）',
                child: _RecentEvents(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _describeReport(ResendReport report) {
  return [
    '再送しました。',
    '送信できた: ${report.sent} 件',
    '一時失敗（未送信のまま）: ${report.retryable} 件',
    '拒否: ${report.rejected} 件',
    if (report.interrupted) '一時失敗が出たため、途中で打ち切りました。残りは後の再送に回します。',
  ].join('\n');
}

String _statusLabel(QueuedEventStatus status) {
  return switch (status) {
    QueuedEventStatus.pending => '未送信',
    QueuedEventStatus.sending => '送信中',
    QueuedEventStatus.sent => '送信済み',
    QueuedEventStatus.rejected => '拒否',
  };
}

String _kindLabel(QueuedEventKind kind) {
  return switch (kind) {
    QueuedEventKind.session => 'セッション',
    QueuedEventKind.location => '位置',
    QueuedEventKind.steps => '歩数',
  };
}

/// When [event] was captured and queued, and when a send was last tried, in
/// the device's local time. The list is ordered by the latter two.
String _eventTimes(QueuedEvent event) {
  final attempted = event.lastAttemptedAt;
  return [
    '取得 ${_clockTime(event.capturedAt)}',
    '追加 ${_clockTime(event.createdAt)}',
    if (attempted != null) '試行 ${_clockTime(attempted)}',
  ].join('  ');
}

String _clockTime(DateTime time) {
  final local = time.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            child,
          ],
        ),
      ),
    );
  }
}

class _ErrorText extends StatelessWidget {
  const _ErrorText(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    return Text(
      message,
      style: TextStyle(color: Theme.of(context).colorScheme.error),
    );
  }
}

class _StatusCounts extends ConsumerWidget {
  const _StatusCounts();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ref
        .watch(queueStatusCountsProvider)
        .when(
          loading: () => const LinearProgressIndicator(),
          error: (error, _) => _ErrorText('キューを読み込めません: $error'),
          data: (counts) => Column(
            children: [
              for (final status in QueuedEventStatus.values)
                Row(
                  children: [
                    Expanded(
                      child: Text('${_statusLabel(status)} (${status.name})'),
                    ),
                    Text(
                      '${counts[status] ?? 0}',
                      key: ValueKey('queue-count-${status.name}'),
                    ),
                  ],
                ),
            ],
          ),
        );
  }
}

class _RecentEvents extends ConsumerWidget {
  const _RecentEvents();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ref
        .watch(recentQueuedEventsProvider)
        .when(
          loading: () => const SizedBox.shrink(),
          error: (error, _) => _ErrorText('イベントを読み込めません: $error'),
          data: (events) => events.isEmpty
              ? const Text('イベントはありません。')
              : Column(
                  children: [for (final event in events) _EventRow(event)],
                ),
        );
  }
}

class _EventRow extends StatelessWidget {
  _EventRow(this.event) : super(key: ValueKey('queue-row-${event.id}'));

  final QueuedEvent event;

  @override
  Widget build(BuildContext context) {
    final failures = event.attemptCount;
    final error = event.lastError;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // The first group of the id is enough to tell rows apart and to
                // find them in the server's tables.
                Text('${_kindLabel(event.kind)}  ${event.id.split('-').first}'),
                Text(
                  _eventTimes(event),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (failures > 0)
                  Text(
                    '失敗 $failures 回${error == null ? '' : ': $error'}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(_statusLabel(event.status)),
        ],
      ),
    );
  }
}

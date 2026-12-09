import 'dart:io';

import 'package:baocode/workspace/delivery_ledger.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:flutter_test/flutter_test.dart';

DeliveryRecord _report(
  String key, {
  String to = 'lead',
  String from = 'worker',
  DateTime? at,
}) => DeliveryRecord(
  deliveryKey: key,
  kind: 'report',
  createdAt: at ?? DateTime(2026, 12, 9, 12),
  targetSessionId: to,
  fromSessionId: from,
  state: 'done',
  text: 'the reply',
  note: 'worker is done',
);

void main() {
  late DateTime now;
  late List<DeliveryRecord> dead;

  setUp(() {
    now = DateTime(2026, 12, 9, 12);
    dead = [];
  });

  DeliveryLedger ledger(PreferenceStore store) => DeliveryLedger(
    store,
    clock: () => now,
    onUndeliverable: dead.add,
    heldRetry: const Duration(seconds: 30),
  );

  test(
    'queued is kept at once; the same key again is the one record',
    () async {
      final store = MemoryPreferenceStore();
      final book = ledger(store);
      await book.load();
      final first = book.enqueue(_report('report:lead:worker:done'));
      final again = book.enqueue(_report('report:lead:worker:done'));
      expect(again, same(first));
      expect(book.records, hasLength(1));
      await book.ensureSaved();
      expect(store.preferences, contains('records'));
    },
  );

  test('lastReportedKey advances only on a successful send', () async {
    final book = ledger(MemoryPreferenceStore());
    await book.load();
    book.enqueue(_report('report:lead:worker:done'));
    expect(book.lastReportedKey('lead'), isNull);
    // Not taken, then held: still nothing reported.
    book.applyOutcome('report:lead:worker:done', DeliveryOutcome.failed);
    expect(book.lastReportedKey('lead'), isNull);
    book.applyOutcome('report:lead:worker:done', DeliveryOutcome.held);
    expect(book.lastReportedKey('lead'), isNull);
    book.applyOutcome('report:lead:worker:done', DeliveryOutcome.delivered);
    expect(book.lastReportedKey('lead'), 'report:lead:worker:done');
    expect(book.isReported('report:lead:worker:done'), isTrue);
  });

  test('held reschedules without spending an attempt; failed backs off '
      'to the cap and dies loudly', () async {
    final book = ledger(MemoryPreferenceStore());
    await book.load();
    final record = book.enqueue(_report('r1'));
    book.applyOutcome('r1', DeliveryOutcome.held);
    expect(record.status, DeliveryStatus.held);
    expect(record.attempts, 0);
    expect(record.nextRetryAt, now.add(const Duration(seconds: 30)));
    for (var i = 1; i <= 5; i++) {
      now = record.nextRetryAt;
      book.applyOutcome('r1', DeliveryOutcome.failed, error: 'nope $i');
      expect(record.attempts, i);
      if (i < 5) {
        expect(record.status, DeliveryStatus.pending);
        expect(record.nextRetryAt.isAfter(now), isTrue);
      }
    }
    expect(record.status, DeliveryStatus.dead);
    expect(record.lastError, 'nope 5');
    expect(dead, hasLength(1));
    expect(book.due(), isEmpty);
  });

  test('a restart delivers what was queued, once; delivered is not '
      'delivered again, and its key dedupes', () async {
    final dir = Directory.systemTemp.createTempSync('ledger-restart');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/delivery_ledger.json';
    final first = ledger(PreferenceStore.file(path));
    await first.load();
    first.enqueue(_report('report:lead:worker:done'));
    await first.ensureSaved();
    // Killed after queueing, before sending.
    final restarted = ledger(PreferenceStore.file(path));
    await restarted.load();
    expect(restarted.pending(kind: 'report'), hasLength(1));
    var sends = 0;
    await restarted.deliverDue((record) async {
      sends++;
      expect(record.deliveryKey, 'report:lead:worker:done');
      return DeliveryOutcome.delivered;
    }, kind: 'report');
    expect(sends, 1);
    expect(restarted.lastReportedKey('lead'), 'report:lead:worker:done');
    // Again after another restart: nothing sent, the key stands.
    final again = ledger(PreferenceStore.file(path));
    await again.load();
    await again.deliverDue((_) async {
      sends++;
      return DeliveryOutcome.delivered;
    }, kind: 'report');
    expect(sends, 1);
    expect(
      again.enqueue(_report('report:lead:worker:done')).status,
      DeliveryStatus.delivered,
    );
    // Its assignment, too, survives.
    again.putAssignment(
      DeliveryAssignment(
        requestId: 'req-1',
        requester: 'lead',
        targetSessionId: 'worker',
        createdAt: now,
      ),
    );
    await again.ensureSaved();
    final third = ledger(PreferenceStore.file(path));
    await third.load();
    expect(third.assignment('req-1')?.targetSessionId, 'worker');
    expect(
      third
          .putAssignment(
            DeliveryAssignment(
              requestId: 'req-1',
              requester: 'lead',
              targetSessionId: 'other',
              createdAt: now,
            ),
          )
          .targetSessionId,
      'worker',
    );
  });

  test('deliverDue holds a busy receiver and sends once it settles', () async {
    final book = ledger(MemoryPreferenceStore());
    await book.load();
    book.enqueue(_report('report:lead:worker:done'));
    var busy = true;
    var sends = 0;
    Future<DeliveryOutcome> send(DeliveryRecord record) async {
      if (busy) return DeliveryOutcome.held;
      sends++;
      return DeliveryOutcome.delivered;
    }

    await book.deliverDue(send, kind: 'report');
    expect(sends, 0);
    expect(book['report:lead:worker:done']!.status, DeliveryStatus.held);
    // Its retry time comes, still busy: held again.
    now = now.add(const Duration(seconds: 31));
    await book.deliverDue(send, kind: 'report');
    expect(sends, 0);
    // Settled.
    busy = false;
    now = now.add(const Duration(seconds: 31));
    await book.deliverDue(send, kind: 'report');
    expect(sends, 1);
    expect(book.lastReportedKey('lead'), 'report:lead:worker:done');
  });

  test('failure retries are bounded; past the cap it is dead and told, '
      'never sent again', () async {
    var tries = 0;
    final book = DeliveryLedger(
      MemoryPreferenceStore(),
      clock: () => now,
      maxAttempts: 3,
      baseBackoff: const Duration(seconds: 1),
      onUndeliverable: dead.add,
    );
    await book.load();
    book.enqueue(_report('report:lead:worker:done'));
    Future<DeliveryOutcome> fail(DeliveryRecord record) async {
      tries++;
      throw StateError('not taken');
    }

    for (var i = 0; i < 10; i++) {
      await book.deliverDue(fail, kind: 'report');
      now = now.add(const Duration(minutes: 10));
    }
    expect(tries, 3);
    expect(dead.single.deliveryKey, 'report:lead:worker:done');
    expect(book['report:lead:worker:done']!.lastError, contains('not taken'));
  });

  test('cancelled is dead and never delivered', () async {
    final book = ledger(MemoryPreferenceStore());
    await book.load();
    book.enqueue(_report('report:lead:worker:done'));
    book.cancel('report:lead:worker:done');
    var sends = 0;
    await book.deliverDue((_) async {
      sends++;
      return DeliveryOutcome.delivered;
    }, kind: 'report');
    expect(sends, 0);
    expect(book['report:lead:worker:done']!.status, DeliveryStatus.dead);
  });

  test('records round-trip whole: a notice keeps its fields and id', () async {
    final store = MemoryPreferenceStore();
    final book = ledger(store);
    await book.load();
    final notice = book.enqueue(
      DeliveryRecord(
        deliveryKey: 'notice:b1:c1:done:1',
        kind: 'notice',
        createdAt: now,
        botId: 'b1',
        chat: 'c1',
        title: 'T',
        project: 'app',
        state: 'done',
        detail: 'd',
      ),
    );
    await book.ensureSaved();
    final restarted = ledger(store);
    await restarted.load();
    final kept = restarted.pending(kind: 'notice', botId: 'b1').single;
    expect(kept.deliveryKey, notice.deliveryKey);
    expect(kept.noticeId, notice.noticeId);
    expect(kept.title, 'T');
    expect(kept.detail, 'd');
  });
}

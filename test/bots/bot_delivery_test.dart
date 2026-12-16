import 'dart:convert';

import 'package:baocode/bots/bot_deliveries.dart';
import 'package:baocode/bots/bot_delivery.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateTime at(int minutes) => DateTime(2026, 11, 12, 14, minutes);

  test('each delivery moves forward only: pending to queued, delivered, '
      'missed or expired; queued to delivered, missed or expired; delivered '
      'to read, missed or expired; missed to delivered or read; nothing out '
      'of read or expired', () {
    final allowed = <String>[];
    for (final from in Delivery.values) {
      for (final to in Delivery.values) {
        if (DeliveryState(from).canMoveTo(to)) {
          allowed.add('${from.name}->${to.name}');
        }
      }
    }
    expect(
      allowed,
      unorderedEquals([
        // To the state it is in: kept, no move (idempotent).
        for (final state in Delivery.values) '${state.name}->${state.name}',
        'pending->queued',
        'pending->delivered',
        'pending->missed',
        'pending->expired',
        'delivered->read',
        'delivered->missed',
        'delivered->expired',
        'queued->delivered',
        'queued->missed',
        'queued->expired',
        'missed->delivered',
        'missed->read',
      ]),
    );
    // Read, and expired, are the end: nothing out of them.
    for (final end in [Delivery.read, Delivery.expired]) {
      for (final to in Delivery.values) {
        if (to == end) continue;
        expect(DeliveryState(end).canMoveTo(to), isFalse, reason: '$end->$to');
      }
    }
  });

  test('a delivery kept through open/move: open is pending, move refuses '
      'what is not allowed and the same state, writes only real moves', () {
    final lines = <Map<String, Object?>>[];
    final deliveries = Deliveries((line) => lines.add(line));
    deliveries.open(1, 'mia', at(0));
    expect(deliveries.state(1, 'mia'), DeliveryState(Delivery.pending, at(0)));
    expect(lines, [
      {
        'seq': 1,
        'member': 'mia',
        'state': 'pending',
        'at': at(0).millisecondsSinceEpoch,
      },
    ]);
    // Opened again: nothing kept, no duplicate.
    deliveries.open(1, 'mia', at(1));
    expect(lines, hasLength(1));
    // read straight from pending: not allowed, none, none written.
    expect(deliveries.move(1, 'mia', Delivery.read, at(1)), isFalse);
    expect(deliveries.state(1, 'mia')!.state, Delivery.pending);
    expect(lines, hasLength(1));
    // missing straight from pending (the turn went by it): allowed.
    expect(deliveries.move(1, 'mia', Delivery.missed, at(1)), isTrue);
    expect(deliveries.state(1, 'mia'), DeliveryState(Delivery.missed, at(1)));
    expect(lines, hasLength(2));
    // and shown it after all: missed -> delivered, allowed.
    expect(deliveries.move(1, 'mia', Delivery.delivered, at(2)), isTrue);
    expect(lines, hasLength(3));
    // Same state again: none, no line (idempotent).
    expect(deliveries.move(1, 'mia', Delivery.delivered, at(3)), isFalse);
    expect(lines, hasLength(3));
    // delivered then missed (the conversation taken): written.
    expect(deliveries.move(1, 'mia', Delivery.missed, at(4)), isTrue);
    expect(deliveries.state(1, 'mia'), DeliveryState(Delivery.missed, at(4)));
    expect(lines, hasLength(4));
    // Missed to read: the member said so after all.
    expect(deliveries.move(1, 'mia', Delivery.read, at(5)), isTrue);
    // Past read, nothing: not back to delivered or missed, not to expired.
    expect(deliveries.move(1, 'mia', Delivery.delivered, at(6)), isFalse);
    expect(deliveries.move(1, 'mia', Delivery.missed, at(6)), isFalse);
    expect(deliveries.move(1, 'mia', Delivery.expired, at(6)), isFalse);
    expect(deliveries.state(1, 'mia'), DeliveryState(Delivery.read, at(5)));
    // Unknown member: none.
    expect(deliveries.move(1, 'leo', Delivery.delivered, at(6)), isFalse);
    expect(deliveries.state(1, 'leo'), isNull);
    // Expired is the end too.
    deliveries.open(2, 'leo', at(0));
    expect(deliveries.move(2, 'leo', Delivery.expired, at(1)), isTrue);
    expect(deliveries.move(2, 'leo', Delivery.delivered, at(2)), isFalse);
    expect(deliveries.move(2, 'leo', Delivery.read, at(2)), isFalse);
    expect(deliveries.state(2, 'leo')!.state, Delivery.expired);
  });

  test('set is what a file has (no line); drop removes one message', () {
    final lines = <Map<String, Object?>>[];
    final deliveries = Deliveries((line) => lines.add(line));
    deliveries.set(3, 'leo', DeliveryState(Delivery.delivered, at(1)));
    expect(lines, isEmpty);
    expect(deliveries.state(3, 'leo')!.state, Delivery.delivered);
    expect(deliveries.length, 1);
    deliveries.drop(3);
    expect(deliveries.length, 0);
    expect(deliveries.state(3, 'leo'), isNull);
  });

  test('deliveryOf names the enum, JSON encodes the states and times', () {
    for (final state in Delivery.values) {
      expect(deliveryOf(state.name), state);
    }
    expect(deliveryOf('nope'), isNull);
    final line = jsonDecode(
      jsonEncode({
        'seq': 2,
        'member': 'leo',
        'state': Delivery.missed.name,
        'at': at(3).millisecondsSinceEpoch,
      }),
    ) as Map<String, Object?>;
    expect(line['state'], 'missed');
    expect(DateTime.fromMillisecondsSinceEpoch(line['at'] as int), at(3));
  });
}

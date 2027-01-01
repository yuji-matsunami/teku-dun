import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:teku_dun/src/sync/network_signal.dart';

void main() {
  late StreamController<List<ConnectivityResult>> changes;
  late StreamSubscription<void> subscription;
  late int signals;

  setUp(() {
    changes = StreamController<List<ConnectivityResult>>();
    signals = 0;
    subscription = ConnectivityNetworkSignal(changes.stream).onOnline
        .listen((_) => signals++);
  });

  tearDown(() async {
    await subscription.cancel();
  });

  Future<void> emit(List<ConnectivityResult> results) async {
    changes.add(results);
    await pumpEventQueue();
  }

  test('オフラインからオンラインになるたびに通知する', () async {
    await emit([ConnectivityResult.none]);
    expect(signals, 0);

    await emit([ConnectivityResult.wifi]);
    expect(signals, 1);

    await emit([ConnectivityResult.none]);
    expect(signals, 1);

    await emit([ConnectivityResult.mobile]);
    expect(signals, 2);
  });

  test('オンラインのまま回線の種類が変わっても通知しない', () async {
    await emit([ConnectivityResult.none]);
    await emit([ConnectivityResult.wifi]);
    expect(signals, 1);

    await emit([ConnectivityResult.mobile]);
    await emit([ConnectivityResult.mobile, ConnectivityResult.vpn]);
    await emit([ConnectivityResult.wifi]);

    expect(signals, 1);
  });

  test('noneの結果が続いても通知しない', () async {
    await emit([ConnectivityResult.none]);
    await emit([ConnectivityResult.none]);

    expect(signals, 0);
  });

  test('noneのほかは、どの種類でもオンラインとして通知する', () async {
    final online = ConnectivityResult.values.where(
      (result) => result != ConnectivityResult.none,
    );

    for (final result in online) {
      await emit([ConnectivityResult.none]);
      final before = signals;

      await emit([result]);

      expect(signals, before + 1, reason: '$result');
    }
  });

  test('最初の結果が既にオンラインなら通知する', () async {
    await emit([ConnectivityResult.wifi]);

    expect(signals, 1);
  });

  test('最初の結果がオフラインなら通知しない', () async {
    await emit([ConnectivityResult.none]);

    expect(signals, 0);
  });

  test('購読をやめると、もとの流れの購読もやめる', () async {
    expect(changes.hasListener, isTrue);

    await subscription.cancel();

    expect(changes.hasListener, isFalse);
  });
}

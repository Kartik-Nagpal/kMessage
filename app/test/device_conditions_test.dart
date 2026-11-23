import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/services/device_conditions.dart';

void main() {
  test('desktop: always allowed', () async {
    final d = DeviceConditions(android: false, query: () async => {'unmetered': false, 'charging': false})..start();
    await d.refresh();
    expect(d.backfillAllowed, isTrue);
  });

  test('android: only on Wi-Fi while charging, with a reason otherwise', () async {
    var st = <String, dynamic>{'unmetered': true, 'charging': false};
    final d = DeviceConditions(android: true, query: () async => st);
    var changes = 0;
    d.addListener(() => changes++);
    d.start();
    await d.refresh();
    expect(d.backfillAllowed, isFalse);
    expect(d.reason, 'Waiting for charging');

    st = {'unmetered': true, 'charging': true};
    await d.refresh();
    expect(d.backfillAllowed, isTrue);
    expect(d.reason, isEmpty);

    st = {'unmetered': false, 'charging': true};
    await d.refresh();
    expect(d.reason, 'Waiting for Wi-Fi');
    expect(changes, greaterThanOrEqualTo(3));
    d.dispose();
  });

  test('android: a failed check blocks the download', () async {
    final d = DeviceConditions(android: true, query: () async => throw Exception('no channel'));
    await d.refresh();
    expect(d.backfillAllowed, isFalse);
  });
}

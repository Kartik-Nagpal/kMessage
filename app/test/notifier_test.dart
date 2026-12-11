import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/services/notifications.dart';

void main() {
  ChatNotice n(String id, int sec, {String conv = 'c'}) =>
      ChatNotice(convId: conv, chatName: 'Chat', body: id, messageId: id, at: DateTime(2026, 1, 1, 0, 0, sec));

  test('a chat\'s messages stack in the order they were sent, whatever order they arrive in', () {
    final x = Notifier.instance;
    x.dismiss('c');
    expect(x.stack(n('b', 2))!.map((m) => m.body), ['b']);
    // An older message that arrived late goes before, not on top.
    expect(x.stack(n('a', 1))!.map((m) => m.body), ['a', 'b']);
    expect(x.stack(n('c', 3))!.map((m) => m.body), ['a', 'b', 'c']);
    expect(x.stack(n('a', 1)), isNull); // already shown
    // Opening or reading the chat starts over.
    x.dismiss('c');
    expect(x.stack(n('d', 4))!.map((m) => m.body), ['d']);
    x.dismiss('c');
  });

  test('notification ids are stable and differ per chat', () {
    expect(Notifier.idFor('abc'), Notifier.idFor('abc'));
    expect(Notifier.idFor('abc'), isNot(Notifier.idFor('abd')));
    expect(Notifier.idFor('abc'), 0x1a47e90b); // FNV-1a, same on every run
    expect(Notifier.idFor('x' * 50), inInclusiveRange(0, 0x7fffffff));
  });
}

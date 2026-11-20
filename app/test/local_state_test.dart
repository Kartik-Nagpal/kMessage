import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kmessage/core_bridge/kcore.dart';
import 'package:kmessage/data/db.dart';
import 'package:kmessage/data/models.dart';
import 'package:kmessage/state/app_state.dart';

Conversation conv(String id, {bool pinned = false, bool unread = false}) => Conversation({
      'id': id,
      'name': 'Conv $id',
      'pinned': pinned,
      'unread': unread,
      'lastMessageAt': DateTime.now().toUtc().toIso8601String(),
    });

void main() {
  late Directory dir;
  late LocalDb db;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kmessage_test');
    db = LocalDb.open(dir.path);
    db.upsertConversations([conv('1'), conv('2'), conv('3'), conv('4', unread: true)]);
  });

  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });

  AppState state() => AppState(Kcore.instance, db, hasSession: false, dataDir: dir.path);

  test('pins persist, reorder, and leave the main list', () {
    final s = state();
    s.togglePin('1');
    s.togglePin('2');
    s.togglePin('3');
    s.movePin('3', 0);
    expect([for (final c in s.pinnedConversations) c.id], ['3', '1', '2']);
    expect([for (final c in s.conversations) c.id], ['4']);

    final reloaded = state(); // simulates an app restart
    expect([for (final c in reloaded.pinnedConversations) c.id], ['3', '1', '2']);
    expect(reloaded.navigationOrder.first, '3');
  });

  test('pin limit is 9', () {
    final s = state();
    for (var i = 0; i < 12; i++) {
      db.upsertConversations([conv('p$i')]);
    }
    final s2 = state();
    for (var i = 0; i < 12; i++) {
      s2.togglePin('p$i');
    }
    expect(s2.pinnedConversations.length, AppState.maxPins);
    expect(s2.lastError, contains('up to 9'));
    s.dispose();
  });

  test('local unread flag toggles without touching Google unread', () {
    final s = state();
    final c1 = s.conversation('1')!;
    expect(s.isUnread(c1), isFalse);
    s.toggleRead('1');
    expect(s.isUnread(s.conversation('1')!), isTrue);
    expect(state().isUnread(state().conversation('1')!), isTrue); // persisted
    s.toggleRead('1');
    expect(s.isUnread(s.conversation('1')!), isFalse);
  });

  group('Google pin sync', () {
    test('Google-pinned chats are appended after the local order', () {
      final s = state();
      s.togglePin('2'); // local-only pin
      s.mergeGooglePins([conv('3', pinned: true), conv('1', pinned: true)]);
      expect([for (final c in s.pinnedConversations) c.id], ['2', '3', '1']);
    });

    test('reordering survives a restart + resync', () {
      final s = state();
      s.mergeGooglePins([conv('1', pinned: true), conv('2', pinned: true), conv('3', pinned: true)]);
      s.movePin('3', 0);
      final restarted = state();
      restarted.mergeGooglePins([conv('1', pinned: true), conv('2', pinned: true), conv('3', pinned: true)]);
      expect([for (final c in restarted.pinnedConversations) c.id], ['3', '1', '2']);
    });

    test('unpinned on the phone → removed; missing from the list → kept', () {
      final s = state();
      s.mergeGooglePins([conv('1', pinned: true), conv('2', pinned: true)]);
      s.mergeGooglePins([conv('1')]); // 1 seen unpinned, 2 not in this (capped) list
      expect([for (final c in s.pinnedConversations) c.id], ['2']);
    });

    test('kMessage-only pins are not removed by a sync', () {
      final s = state();
      s.togglePin('4');
      s.mergeGooglePins([conv('4')]); // Google says not pinned (we could not write it)
      expect(s.isPinned('4'), isTrue);
      expect(state().isPinned('4'), isTrue); // persisted across restart
    });
  
    test('unpinning a Google-pinned chat sticks across syncs and restarts', () {
      db.upsertConversations([conv('1', pinned: true)]); // cached as Google-pinned
      final s = state();
      s.mergeGooglePins([conv('1', pinned: true)]);
      expect(s.isPinned('1'), isTrue);
      s.togglePin('1'); // unpin in kMessage
      s.mergeGooglePins([conv('1', pinned: true)]); // live event: Google still says pinned
      expect(s.isPinned('1'), isFalse);
      final restarted = state();
      restarted.mergeGooglePins([conv('1', pinned: true)]);
      expect(restarted.isPinned('1'), isFalse);
      // Once Google also reports it unpinned, the override clears, so a later
      // re-pin on the phone shows up again.
      restarted.mergeGooglePins([conv('1')]);
      restarted.mergeGooglePins([conv('1', pinned: true)]);
      expect(restarted.isPinned('1'), isTrue);
    });

    test('migration: pre-sync local pins are kept as kMessage-only', () {
      db.setKv('pins', '["2","3"]'); // Phase 2 data, no local_pins key yet
      final s = state();
      s.mergeGooglePins([conv('2'), conv('3')]);
      expect([for (final c in s.pinnedConversations) c.id], ['2', '3']);
    });
  });
}

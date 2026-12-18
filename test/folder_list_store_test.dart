import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/data/folder_list_store.dart';
import 'package:myemail/data/graph/well_known_folder_store.dart';
import 'package:myemail/data/imap/imap_transport.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

/// The folder list kept in preferences, which the app reads at start-up and
/// before every delete (to find Trash).
///
/// Every other test uses the in-memory store, so what is actually written
/// to the device, and what happens when it cannot be read back, was never
/// run.
void main() {
  late SharedPreferencesWithCache prefs;
  late PrefsFolderListStore store;

  setUp(() async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    prefs = await SharedPreferencesWithCache.create(
      cacheOptions: const SharedPreferencesWithCacheOptions(),
    );
    store = PrefsFolderListStore(prefs);
  });

  test('every role and the server-managed mark come back as written',
      () async {
    final folders = [
      for (final (i, role) in FolderRole.values.indexed)
        RemoteFolder(
          path: 'Folder $i',
          role: role,
          isServerManaged: i.isEven,
          unread: i,
          total: i * 10,
        ),
    ];

    await store.write('acct', folders);
    final back = store.read('acct')!;

    expect([for (final f in back) f.path], [for (final f in folders) f.path]);
    expect([for (final f in back) f.role], FolderRole.values);
    expect([for (final f in back) f.isServerManaged],
        [for (final f in folders) f.isServerManaged]);
    expect([for (final f in back) f.unread], [for (final f in folders) f.unread]);
    expect([for (final f in back) f.total], [for (final f in folders) f.total]);
  });

  test('nothing stored reads as nothing', () {
    expect(store.read('acct'), isNull);
    expect(store.writtenAt('acct'), isNull);
  });

  test('says when it was written, for the background worker, and forgets '
      'that with the list', () async {
    // The push worker takes a Microsoft list the app wrote moments ago
    // rather than walking the mailbox beside the app: see
    // BackgroundSync.listedLately.
    final before = DateTime.now();
    await store.write('acct', const [
      RemoteFolder(path: 'INBOX', role: FolderRole.inbox),
    ]);

    final at = store.writtenAt('acct')!;
    expect(at.isBefore(before.subtract(const Duration(seconds: 1))), isFalse);
    expect(at.isAfter(DateTime.now().add(const Duration(seconds: 1))),
        isFalse);
    // Read again as another isolate reads it, from what was written.
    final elsewhere = PrefsFolderListStore(
      await SharedPreferencesWithCache.create(
        cacheOptions: const SharedPreferencesWithCacheOptions(),
      ),
    );
    expect(elsewhere.writtenAt('acct'), at);

    await store.delete('acct');
    expect(store.writtenAt('acct'), isNull);
  });

  group('a stored list that cannot be read is treated as none', () {
    // Each of these used to throw out of read(), and every delete on the
    // account failed with the raw error.
    Future<void> stored(String raw) =>
        prefs.setString('folders.v1.acct', raw);

    test('a role this build does not know', () async {
      await stored('[{"path":"INBOX","role":"somethingNew"}]');
      expect(store.read('acct'), isNull);
    });

    test('an entry with no path', () async {
      await stored('[{"role":"inbox"}]');
      expect(store.read('acct'), isNull);
    });

    test('an entry of the wrong kind', () async {
      await stored('["INBOX"]');
      expect(store.read('acct'), isNull);
    });

    test('JSON that is not a list', () async {
      await stored('{"path":"INBOX","role":"inbox"}');
      expect(store.read('acct'), isNull);
    });

    test('text that is not JSON', () async {
      await stored('not json');
      expect(store.read('acct'), isNull);
    });
  });

  group('which folder is the Inbox on a Microsoft account', () {
    // Kept in preferences so the background worker, which builds its engine
    // afresh on every run, does not ask Microsoft every time.
    late PrefsWellKnownFolderStore known;

    setUp(() => known = PrefsWellKnownFolderStore(prefs));

    test('comes back as written, and when it was asked', () async {
      final at = DateTime.utc(2026, 11, 16, 9, 30);
      await known.write('acct',
          WellKnownFolders(const {'inbox': 'AAMk=', 'sentitems': 'AQMk/'}, at));

      // Read through a second store over the same file, as the worker does.
      final again = await SharedPreferencesWithCache.create(
        cacheOptions: const SharedPreferencesWithCacheOptions(),
      );
      final back = PrefsWellKnownFolderStore(again).read('acct')!;

      expect(back.ids, {'inbox': 'AAMk=', 'sentitems': 'AQMk/'});
      expect(back.askedAt, at);
    });

    test('nothing stored, or nothing readable, reads as nothing', () async {
      expect(known.read('acct'), isNull);
      for (final raw in [
        'not json',
        '[]',
        '{}',
        '{"ids":{"inbox":"x"}}',
        // Read as kept, this threw later, outside any guard.
        '{"ids":{"inbox":1},"at":"2026-11-16T09:00:00.000Z"}',
      ]) {
        await prefs.setString('graph.wellKnown.v1.acct', raw);
        expect(known.read('acct'), isNull, reason: raw);
      }
    });

    test('is gone once deleted', () async {
      await known.write(
          'acct', WellKnownFolders(const {'inbox': 'x'}, DateTime.utc(2026)));
      await known.delete('acct');
      expect(known.read('acct'), isNull);
    });
  });
}

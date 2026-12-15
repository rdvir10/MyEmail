import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myemail/data/auth/oauth_token.dart';
import 'package:myemail/data/credential_store.dart';
import 'package:myemail/data/duet/duet_uploader.dart';
import 'package:myemail/data/sample/sample_mail_engine.dart';
import 'package:myemail/data/ui_state_store.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/duet_settings.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:myemail/domain/mail_folder.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/state/duet_providers.dart';
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/settings/duet_screen.dart';
import 'package:myemail/ui/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

/// A copy of the device's settings, read once as the app and the worker
/// each read theirs. Set up [SharedPreferencesAsyncPlatform.instance]
/// first.
Future<UiStateStore> _copy() async => PrefsUiStateStore(
      await SharedPreferencesWithCache.create(
        cacheOptions: const SharedPreferencesWithCacheOptions(),
      ),
    );

/// Secrets in memory, whose writes wait for [gate] while there is one.
class _HeldSecrets extends MemoryCredentialStore {
  Completer<void>? gate;

  @override
  Future<void> writeSecret(String accountId, String secret) async {
    await gate?.future;
    await super.writeSecret(accountId, secret);
  }
}

/// Secrets in memory, whose reads wait for [gate] while there is one.
class _SlowSecrets extends MemoryCredentialStore {
  Completer<void>? gate;

  @override
  Future<String?> readSecret(String accountId) async {
    await gate?.future;
    return super.readSecret(accountId);
  }
}

/// Secrets in memory, whose reads, writes or deletes fail while told to,
/// as the phone's Keystore may.
class _FailingSecrets extends MemoryCredentialStore {
  bool reads = false;
  bool writes = false;
  bool deletes = false;

  static Never _fail() => throw PlatformException(
      code: 'KeyStoreException', message: 'the Keystore would not');

  @override
  Future<String?> readSecret(String accountId) async =>
      reads ? _fail() : super.readSecret(accountId);

  @override
  Future<void> writeSecret(String accountId, String secret) async =>
      writes ? _fail() : super.writeSecret(accountId, secret);

  @override
  Future<void> deleteSecret(String accountId) async =>
      deletes ? _fail() : super.deleteSecret(accountId);
}

/// The sample mail, whose texts or Inbox fail to load while told to, with
/// errors that quote the mail, as a server's may.
class _QuotingEngine extends SampleMailEngine {
  /// A message whose text will not load.
  String? noTextFor;

  /// Whether no account's folders will load.
  bool noFolders = false;

  @override
  Future<MailBody> loadMessageBody(String messageId) async {
    if (messageId == noTextFor) throw StateError('Subject: Lunch with Dana');
    return super.loadMessageBody(messageId);
  }

  @override
  Future<List<MailFolder>> cachedFolders(String accountId) async {
    if (noFolders) throw StateError('IMAP: no INBOX for dana@example.com');
    return super.cachedFolders(accountId);
  }
}

/// A pass stopped on its way at the upload of [account] (its clear, where
/// [clear]): [reached] once it is sent, kept by the connector once [go]
/// completes, and [kept] then.
///
/// Where [begun], the connector has begun it before it waits, so a clear
/// that comes meanwhile makes it give the upload way. Where [held], its
/// answer waits for [answer]. Where [lost], no answer comes in time: the
/// pass is told so at once, and the connector keeps it later all the same.
class _Stop {
  _Stop(
    this.account, {
    this.clear = false,
    this.begun = false,
    this.held = false,
    this.lost = false,
  });

  final String account;
  final bool clear;
  final bool begun;
  final bool held;
  final bool lost;
  final reached = Completer<void>();
  final go = Completer<void>();
  final kept = Completer<void>();
  final answer = Completer<void>();

  /// Let go, and answered: for a test's end.
  void letGo() {
    if (!go.isCompleted) go.complete();
    if (!answer.isCompleted) answer.complete();
  }
}

/// The device's store, counting what is written to it, by key.
class _Counting extends MemoryUiStateStore {
  final writes = <String, int>{};

  @override
  Future<void> writeString(String key, String? value) {
    writes.update(key, (n) => n + 1, ifAbsent: () => 1);
    return super.writeString(key, value);
  }
}

/// The device's store, where something else happens just after [key] is
/// read fresh for the [nth] time, its answer already given: as another
/// part of the app writes between a pass's read and what it does next.
class _Between extends MemoryUiStateStore {
  _Between(this.key, this.nth, this.meanwhile);

  final String key;
  final int nth;
  final Future<void> Function() meanwhile;
  var _reads = 0;

  @override
  Future<String?> readFresh(String key) async {
    final value = await super.readFresh(key);
    if (key == this.key && ++_reads == nth) await meanwhile();
    return value;
  }
}

/// MyEmail's half of the connector for Claude (#2): what it sends to the
/// connector, and Settings, Claude (Duet).
void main() {
  test('the settings read back, Hadco read-once at first', () {
    const s = DuetSettings(
      enabled: true,
      accounts: {'a', 'h'},
      readOnce: {'h'},
    );
    expect(DuetSettings.fromJson(s.toJson()), s);
    expect(DuetSettings.fromJson(null), const DuetSettings());
    expect(DuetSettings.fromJson('{nonsense'), const DuetSettings());
    expect(DuetSettings.readOnceByDefault('RDvir@hadco-metal.com'), isTrue);
    expect(DuetSettings.readOnceByDefault('ron@myhomestudio.club'), isFalse);
  });

  group('the uploader', () {
    late SampleMailEngine engine;
    late MemoryUiStateStore ui;
    late MemoryCredentialStore secrets;
    late List<http.Request> requests;
    late int status;
    late DateTime now;

    /// The accounts on the connector, as the requests it kept left them.
    late Set<String> onConnector;

    /// Each account's generation on the connector, new at each clear: an
    /// upload begun in another gives way, as the connector's does.
    late Map<String, int> generations;

    DuetUploader uploader([UiStateStore? over]) => DuetUploader(
          engine: engine,
          ui: over ?? ui,
          secrets: secrets,
          clock: () => now,
          client: MockClient((request) async {
            requests.add(request);
            return http.Response(jsonEncode({'stored': 1}), status);
          }),
        );

    /// An uploader through [store] whose connector keeps each request in
    /// [onConnector], then answers it as [answer] says, or with a 200: it
    /// keeps an upload before it answers, so one answered otherwise, or not
    /// at all, may be on it all the same. A request of [stops] waits as its
    /// stop says.
    DuetUploader keeping(
      UiStateStore store, {
      List<_Stop> stops = const [],
      Future<http.Response> Function()? answer,
    }) =>
        DuetUploader(
          engine: engine,
          ui: store,
          secrets: secrets,
          clock: () => now,
          client: MockClient((request) async {
            requests.add(request);
            final sent = jsonDecode(request.body) as Map;
            final account = '${(sent['account'] as Map)['key']}';
            final clear = sent['clear'] == true;
            final stop = stops
                .where((s) =>
                    !s.reached.isCompleted &&
                    s.account == account &&
                    s.clear == clear)
                .firstOrNull;
            // What the connector does with it: true where it kept it.
            bool keep(int began) {
              if (clear) {
                onConnector.remove(account);
                generations[account] = (generations[account] ?? 0) + 1;
                return true;
              }
              if ((generations[account] ?? 0) != began) return false;
              onConnector.add(account);
              return true;
            }

            var began = generations[account] ?? 0;
            if (stop != null) {
              stop.reached.complete();
              if (stop.lost) {
                unawaited(stop.go.future.then((_) {
                  keep(generations[account] ?? 0);
                  stop.kept.complete();
                }));
                throw TimeoutException('no answer');
              }
              await stop.go.future;
              if (!stop.begun) began = generations[account] ?? 0;
            }
            final kept = keep(began);
            if (stop != null) {
              stop.kept.complete();
              if (stop.held) await stop.answer.future;
            }
            if (!kept) {
              return http.Response(
                  jsonEncode({'stored': 0, 'clearedMeanwhile': true}), 200);
            }
            return answer == null ? http.Response('{}', 200) : await answer();
          }),
        );

    Map<String, Object?> body(int i) =>
        (jsonDecode(requests[i].body) as Map).cast<String, Object?>();

    /// The record of what is on the connector, by account, as the device
    /// has it: the ids sent.
    Future<Map<String, Object?>> recordIn(UiStateStore store) async =>
        (jsonDecode(await store.readFresh(UiStateKeys.duetSent) ?? '{}')
                as Map)
            .cast<String, Object?>();

    Future<String> inboxOf(String accountId) async {
      final folders = await engine.loadFolders(accountId);
      final inbox = folders.firstWhere((f) => f.role == FolderRole.inbox);
      await engine.loadMessages(inbox.id);
      return inbox.id;
    }

    setUp(() async {
      engine = SampleMailEngine();
      ui = MemoryUiStateStore();
      secrets = MemoryCredentialStore();
      requests = [];
      status = 200;
      now = DateTime.now();
      onConnector = {};
      generations = {};
      await inboxOf('acct-personal');
      await inboxOf('acct-side');
    });

    Future<void> switchOn(DuetSettings settings) async {
      await ui.writeString(UiStateKeys.duet, settings.toJson());
      await secrets.writeSecret(DuetUploader.keyName, 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6');
    }

    test('off, or with no key, nothing is sent', () async {
      expect((await uploader().run()).ran, isFalse);
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'}).toJson(),
      );
      expect((await uploader().run()).ran, isFalse, reason: 'no key yet');
      expect(requests, isEmpty);
    });

    test("a keep account's newest messages, as text, with what its Inbox "
        'holds; each sent once', () async {
      await switchOn(const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      final first = await uploader().run();
      expect(first.ran, isTrue);
      expect(first.sent, DuetUploader.perPass);
      expect(first.line, 'Sent ${DuetUploader.perPass} messages');

      final sent = body(0);
      expect(requests.single.url.path, '/api/upload');
      expect(requests.single.headers['X-MyEmail-Upload-Key'], 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6');
      expect(sent['account'], {
        'key': 'acct-personal',
        'name': 'Personal',
        'policy': 'keep',
      });
      final messages = (sent['messages'] as List).cast<Map>();
      expect(messages, hasLength(DuetUploader.perPass));
      expect(messages.first.keys,
          containsAll(['id', 'from', 'to', 'date', 'subject', 'text']));
      expect((messages.first['text'] as String), isNotEmpty);
      expect((sent['keep'] as List), isNotEmpty);

      // Too soon for another pass, then forced: the rest of the newest, not
      // the ones already sent.
      expect((await uploader().run()).ran, isFalse, reason: 'every five minutes');
      final again = await uploader().run(force: true);
      final second = (body(1)['messages'] as List).cast<Map>();
      expect(second.map((m) => m['id']).toSet().intersection(
            messages.map((m) => m['id']).toSet(),
          ), isEmpty);
      expect(again.sent, DuetUploader.newest - DuetUploader.perPass);

      // Forgotten, the newest go again.
      await uploader().forgetSent();
      await uploader().run(force: true);
      expect((body(2)['messages'] as List), hasLength(DuetUploader.perPass));
    });

    test('a read-once account: only the last day, and no Inbox list',
        () async {
      await switchOn(const DuetSettings(
        enabled: true,
        accounts: {'acct-side'},
        readOnce: {'acct-side'},
      ));
      await uploader().run();
      final sent = body(0);
      expect((sent['account'] as Map)['policy'], 'readOnce');
      expect(sent.containsKey('keep'), isFalse);
      for (final m in (sent['messages'] as List).cast<Map>()) {
        final date = DateTime.parse(m['date'] as String);
        expect(now.difference(date), lessThan(DuetUploader.readOnceWindow));
      }
    });

    test('an account no longer ticked is taken off the connector', () async {
      await switchOn(const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      await uploader().run();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-side'}).toJson(),
      );
      await uploader().run(force: true);
      final clear = requests.map((r) => jsonDecode(r.body) as Map).firstWhere(
            (b) => b['clear'] == true,
          );
      expect((clear['account'] as Map)['key'], 'acct-personal');
    });

    /// The accounts the requests from the [from]th on took off the
    /// connector, and those they sent to it.
    ({List<String> cleared, List<String> sent}) since(int from) {
      final bodies = [
        for (var i = from; i < requests.length; i++) body(i),
      ];
      String keyOf(Map<String, Object?> b) => '${(b['account'] as Map)['key']}';
      return (
        cleared: [for (final b in bodies) if (b['clear'] == true) keyOf(b)],
        sent: [for (final b in bodies) if (b['clear'] != true) keyOf(b)],
      );
    }

    test('a removed account is taken off the connector', () async {
      // Ticked when it was removed: nothing ever cleared it, and Duet went
      // on reading that Inbox.
      await switchOn(const DuetSettings(
        enabled: true,
        accounts: {'acct-personal', 'acct-side'},
      ));
      await uploader().run();
      expect(since(0).sent, unorderedEquals(['acct-personal', 'acct-side']));
      await engine.removeAccount('acct-side');

      final from = requests.length;
      await uploader().run(force: true);
      expect(since(from).cleared, ['acct-side']);
      expect(since(from).sent, ['acct-personal']);
      final after = requests.length;
      await uploader().run(force: true);
      expect(since(after).cleared, isEmpty, reason: 'cleared once');
    });

    test('switched off, what was sent is taken off the connector', () async {
      await switchOn(const DuetSettings(
        enabled: true,
        accounts: {'acct-personal', 'acct-side'},
      ));
      await uploader().run();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(
          enabled: false,
          accounts: {'acct-personal', 'acct-side'},
        ).toJson(),
      );

      // At the next pass, with no Send now.
      now = now.add(const Duration(minutes: 6));
      final from = requests.length;
      final off = await uploader().run();
      expect(
        since(from).cleared,
        unorderedEquals(['acct-personal', 'acct-side']),
      );
      expect(since(from).sent, isEmpty);
      expect(off.line, 'Cleared from your connector');

      final after = requests.length;
      expect((await uploader().run(force: true)).ran, isFalse,
          reason: 'nothing left on the connector');
      expect(requests, hasLength(after));
    });

    test('Remove key first: only the clears waiting go, and nothing is sent '
        '(#8)', () async {
      await switchOn(const DuetSettings(
        enabled: true,
        accounts: {'acct-personal', 'acct-side'},
      ));
      expect(await uploader().clearWaiting(), (waiting: 0, problem: null));
      expect(requests, isEmpty, reason: 'nothing waits: nothing asked');

      await uploader().run();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'})
            .toJson(),
      );
      final from = requests.length;
      expect(await uploader().clearWaiting(), (waiting: 1, problem: null));
      expect(since(from).cleared, ['acct-side']);
      expect(since(from).sent, isEmpty, reason: 'only the clears');
      expect((await recordIn(ui)).keys, ['acct-personal']);
      final said = jsonDecode(ui.readString(UiStateKeys.duetStatus)!) as Map;
      expect((said['line'], said['ok']), ('Cleared from your connector', true));

      // Switched off, and the connector out of reach: said, and still on
      // the record for the next pass.
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: false, accounts: {'acct-personal'})
            .toJson(),
      );
      final offline = DuetUploader(
        engine: engine,
        ui: ui,
        secrets: secrets,
        clock: () => now,
        client: MockClient((_) async => throw Exception('no network')),
      );
      expect(await offline.clearWaiting(),
          (waiting: 1, problem: 'Could not reach the connector.'));
      expect((await recordIn(ui)).keys, ['acct-personal']);
    });

    test('Send everything again still clears an account unticked', () async {
      // It forgot every account sent, so one unticked just before stayed
      // on the connector for good.
      await switchOn(const DuetSettings(
        enabled: true,
        accounts: {'acct-personal', 'acct-side'},
      ));
      await uploader().run();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'}).toJson(),
      );

      await uploader().forgetSent();
      final from = requests.length;
      await uploader().run(force: true);
      expect(since(from).cleared, ['acct-side']);
      expect(since(from).sent, ['acct-personal']);
      expect(
        (body(requests.length - 1)['messages'] as List),
        hasLength(DuetUploader.perPass),
        reason: 'the newest go again',
      );
    });

    group('an account the connector may hold is on the record, so it is '
        'cleared (Duet review #5)', () {
      // Recorded only once the connector said it took it, and only at the
      // end of the pass, an account whose first upload was kept but
      // answered otherwise, or not at all, was never recorded: unticked, or
      // with the switch off, it was never cleared, and Duet went on reading
      // that Inbox.

      test('kept but answered with a failure, then unticked', () async {
        await switchOn(
            const DuetSettings(enabled: true, accounts: {'acct-personal'}));
        final failed = await keeping(
          ui,
          answer: () async => http.Response('{}', 500),
        ).run();
        expect(failed.line, 'The connector refused it (HTTP 500).');
        expect(onConnector, {'acct-personal'});
        expect(await recordIn(ui), {'acct-personal': []},
            reason: 'on the record, with nothing counted sent');

        await switchOn(const DuetSettings(enabled: true));
        final from = requests.length;
        await keeping(ui).run(force: true);
        expect(since(from).cleared, ['acct-personal']);
        expect(onConnector, isEmpty);
        final after = requests.length;
        await keeping(ui).run(force: true);
        expect(requests, hasLength(after), reason: 'cleared once');
      });

      test('kept but not answered in time, then switched off', () async {
        await switchOn(
            const DuetSettings(enabled: true, accounts: {'acct-personal'}));
        final failed = await keeping(
          ui,
          answer: () async => throw TimeoutException('no answer'),
        ).run();
        expect(failed.line, 'Could not reach the connector.');
        expect(onConnector, {'acct-personal'});

        await ui.writeString(
          UiStateKeys.duet,
          const DuetSettings(enabled: false, accounts: {'acct-personal'})
              .toJson(),
        );
        // The next pass, once the wait after a failure is over (#10).
        now = now.add(const Duration(minutes: 11));
        final from = requests.length;
        final off = await keeping(ui).run();
        expect(since(from).cleared, ['acct-personal']);
        expect(off.line, 'Cleared from your connector');
        expect(onConnector, isEmpty);
      });

      test('a pass stopped on its way, after an upload the connector took',
          () async {
        // The worker's step is cut off after three minutes, and Android may
        // stop it sooner: what the pass sent was kept only at its end.
        await switchOn(const DuetSettings(
          enabled: true,
          accounts: {'acct-personal', 'acct-side'},
        ));
        final stop = _Stop('acct-side');
        final stopped = keeping(ui, stops: [stop]).run();
        addTearDown(() async {
          stop.go.complete();
          await stopped;
        });
        await stop.reached.future;
        expect(since(0).sent, ['acct-personal', 'acct-side']);
        Set<Object?> idsIn(int i) =>
            {for (final m in (body(i)['messages'] as List).cast<Map>()) m['id']};
        final taken = idsIn(0);
        expect(taken, hasLength(DuetUploader.perPass));

        // Side unticked, and the next pass.
        await switchOn(
            const DuetSettings(enabled: true, accounts: {'acct-personal'}));
        final from = requests.length;
        await keeping(ui).run(force: true);
        expect(since(from).cleared, ['acct-side']);
        expect(since(from).sent, ['acct-personal']);
        final again = idsIn(requests.length - 1);
        expect(again.intersection(taken), isEmpty,
            reason: 'what the connector took is not sent again');
        expect(again, hasLength(DuetUploader.newest - DuetUploader.perPass));
      });
    });

    test('an upload with no new mail leaves the record of what was sent '
        'unwritten: each write is one to the device', () async {
      final store = _Counting();
      await store.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'})
            .toJson(),
      );
      await secrets.writeSecret(
          DuetUploader.keyName, 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6');
      await keeping(store).run();
      now = now.add(const Duration(minutes: 6));
      await keeping(store).run();
      // A message gone from the Inbox: sent again, with nothing new.
      final inbox = (await engine.cachedFolders('acct-personal'))
          .firstWhere((f) => f.role == FolderRole.inbox);
      final list = await engine.cachedMessages(inbox.id, limit: 500);
      await engine.deleteMessages([list.last.id]);
      now = now.add(const Duration(minutes: 6));
      store.writes.clear();
      await keeping(store).run();
      expect(requests, hasLength(3));
      expect(body(2)['messages'], isEmpty);
      expect(store.writes[UiStateKeys.duetSent], isNull);
    });

    group('a pass that would change nothing on the connector (#185)', () {
      // Each upload rewrites the account's file in the connector's Blob
      // store, and a pass every five minutes with nothing new could use up
      // the store's monthly allowance.

      /// The next pass, [after] the one before.
      Future<DuetResult> later([Duration after = const Duration(minutes: 6)]) {
        now = now.add(after);
        return uploader().run();
      }

      /// A keep account switched on and its newest messages all sent: the
      /// first pass sends twenty, the next the other ten.
      Future<void> allSent() async {
        await switchOn(
            const DuetSettings(enabled: true, accounts: {'acct-personal'}));
        await uploader().run();
        await later();
        expect(requests, hasLength(2));
      }

      test('a keep account with nothing new is not sent again until a few '
          'hours have passed', () async {
        await allSent();
        final quiet = await later();
        expect(requests, hasLength(2), reason: 'nothing new, the same Inbox');
        expect(quiet.ran, isTrue);
        expect(quiet.sent, 0);
        expect(quiet.line, 'Up to date');
        final kept = jsonDecode(ui.readString(UiStateKeys.duetStatus)!) as Map;
        expect(kept['line'], 'Up to date');
        expect(kept['ok'], isTrue);
        await later(const Duration(hours: 1));
        expect(requests, hasLength(2));

        // Sent all the same every few hours, so the connector's copy
        // cannot drift from the device's for long.
        await later(DuetUploader.resendAfter);
        expect(requests, hasLength(3));
        expect(body(2)['messages'], isEmpty);
        expect((body(2)['keep'] as List).toSet(),
            (body(1)['keep'] as List).toSet());
        await later();
        expect(requests, hasLength(3));
      });

      test('Send now and Send everything again always send', () async {
        await allSent();
        await uploader().run(force: true);
        expect(requests, hasLength(3), reason: 'Send now');
        expect(body(2)['messages'], isEmpty);
        await uploader().forgetSent();
        await uploader().run(force: true);
        expect(requests, hasLength(4), reason: 'Send everything again');
        expect(body(3)['messages'] as List, hasLength(DuetUploader.perPass));
      });

      test('a message gone from the Inbox still leaves the connector at the '
          'next pass', () async {
        await allSent();
        await later();
        expect(requests, hasLength(2));
        final gone = (body(1)['keep'] as List).first as String;
        await engine.deleteMessages([gone]);
        await later();
        expect(requests, hasLength(3));
        expect(body(2)['keep'] as List, isNot(contains(gone)));
      });

      test('a read-once account with nothing new, and nothing gone from its '
          'Inbox, is sent once an hour, not every pass (#24)', () async {
        // Sent every pass, some 288 times a day, each a rewrite of its
        // file on the connector. Nothing on the connector waits on it: a
        // read-once upload carries no list of what the Inbox holds, and
        // the connector takes out what is past its day as Duet reads.
        const readOnce = DuetSettings(
          enabled: true,
          accounts: {'acct-personal'},
          readOnce: {'acct-personal'},
        );
        await allSent();
        await switchOn(readOnce);
        await later();
        expect(requests, hasLength(3), reason: 'a policy changed is sent');
        expect(body(2)['messages'], isEmpty);
        expect((body(2)['account'] as Map)['policy'], 'readOnce');
        expect(body(2).containsKey('keep'), isFalse);
        final quiet = await later();
        expect(requests, hasLength(3), reason: 'nothing new, nothing gone');
        expect(quiet.line, 'Up to date');
        await later(const Duration(minutes: 40));
        expect(requests, hasLength(3));
        await later(DuetUploader.readOnceResendAfter);
        expect(requests, hasLength(4), reason: 'an hour on, sent all the same');
        expect(body(3)['messages'], isEmpty);
        await later();
        expect(requests, hasLength(4));

        // A message gone from its Inbox: sent at the next pass.
        final inbox = (await engine.cachedFolders('acct-personal'))
            .firstWhere((f) => f.role == FolderRole.inbox);
        final list = await engine.cachedMessages(inbox.id, limit: 500);
        await engine.deleteMessages([list.last.id]);
        await later();
        expect(requests, hasLength(5));

        // Send now, a new key, a new address: never left.
        await uploader().run(force: true);
        expect(requests, hasLength(6), reason: 'Send now');
        await uploader().keepKey('BCDE-FGHJ-KMNP-QRST-UVWX-YZ23');
        await later();
        expect(requests, hasLength(7), reason: 'a new key');
        expect(requests.last.headers['X-MyEmail-Upload-Key'],
            'BCDE-FGHJ-KMNP-QRST-UVWX-YZ23');
        await ui.writeString(
          UiStateKeys.duet,
          const DuetSettings(
            enabled: true,
            server: 'https://other.example',
            accounts: {'acct-personal'},
            readOnce: {'acct-personal'},
          ).toJson(),
        );
        await later();
        expect(requests, hasLength(8), reason: 'a new address');
        expect(requests.last.url.host, 'other.example');

        // Unticked, it is cleared; ticked again, sent at the next pass.
        await ui.writeString(
          UiStateKeys.duet,
          const DuetSettings(enabled: true, server: 'https://other.example')
              .toJson(),
        );
        await later();
        expect(since(8).cleared, ['acct-personal']);
        await ui.writeString(
          UiStateKeys.duet,
          const DuetSettings(
            enabled: true,
            server: 'https://other.example',
            accounts: {'acct-personal'},
            readOnce: {'acct-personal'},
          ).toJson(),
        );
        await later();
        expect(since(9).sent, ['acct-personal']);

        // Back to keep, it is sent: the connector last took it as
        // read-once, whatever it took before that.
        await ui.writeString(
          UiStateKeys.duet,
          const DuetSettings(
            enabled: true,
            server: 'https://other.example',
            accounts: {'acct-personal'},
          ).toJson(),
        );
        await later();
        expect(requests, hasLength(11));
        expect((body(10)['account'] as Map)['policy'], 'keep');
      });

      test('a new connector address is sent to at the next pass', () async {
        await allSent();
        await switchOn(const DuetSettings(
          enabled: true,
          server: 'https://other.example',
          accounts: {'acct-personal'},
        ));
        await later();
        expect(requests, hasLength(3));
        expect(requests.last.url.host, 'other.example');
      });

      test('one the connector refused is sent again at the next pass',
          () async {
        await allSent();
        status = 500;
        await uploader().run(force: true);
        expect(requests, hasLength(3));
        // It may have been kept before the answer was lost, or not at all:
        // what the connector holds is not known, so it is not assumed. The
        // next pass, once the wait after a failure is over (#10).
        status = 200;
        await later(const Duration(minutes: 11));
        expect(requests, hasLength(4));
        await later();
        expect(requests, hasLength(4));
      });
    });

    group('the app and the worker, each with its own copy of the settings',
        () {
      // The worker reads its copy again each pass; the app, kept alive for
      // hours by push, does not, and its copy had none of what the worker
      // sent.
      late UiStateStore app;
      late UiStateStore worker;

      setUp(() async {
        SharedPreferencesAsyncPlatform.instance =
            InMemorySharedPreferencesAsync.empty();
        app = await _copy();
        await app.writeString(
          UiStateKeys.duet,
          const DuetSettings(enabled: true, accounts: {'acct-personal'})
              .toJson(),
        );
        worker = await _copy();
        await secrets.writeSecret(
            DuetUploader.keyName, 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6');
      });

      Set<Object?> idsIn(int i) =>
          {for (final m in (body(i)['messages'] as List).cast<Map>()) m['id']};

      test('what the worker sent is not sent again by the app', () async {
        await uploader(worker).run();
        expect(idsIn(0), hasLength(DuetUploader.perPass));

        now = now.add(const Duration(minutes: 6));
        await uploader(app).run();
        expect(idsIn(1).intersection(idsIn(0)), isEmpty);
      });

      test('sent by the worker a moment ago, the app waits its five minutes',
          () async {
        await uploader(worker).run();
        now = now.add(const Duration(minutes: 2));
        expect((await uploader(app).run()).ran, isFalse);
        expect(requests, hasLength(1));
      });

      test('what the app last sent, the worker knows, and sends nothing new '
          'again (#185)', () async {
        await uploader(app).run();
        now = now.add(const Duration(minutes: 6));
        await uploader(app).run();
        expect(requests, hasLength(2), reason: 'the newest thirty, all sent');

        // The worker's copy was read before either pass.
        now = now.add(const Duration(minutes: 6));
        final quiet = await uploader(worker).run();
        expect(quiet.ran, isTrue);
        expect(requests, hasLength(2));
      });

      group('a Send now while the worker is part way through a pass (#185)',
          () {
        // Each pass wrote back every record it had read at its start, and
        // the last to finish won. A record could then describe an upload
        // the connector did not take last, and the next pass skip an
        // account whose new message had since been deleted: it stayed on
        // the connector for hours, where it used to leave at the next pass.
        late Completer<void> hold;
        late Completer<void> held;
        String? holdOn;

        setUp(() {
          hold = Completer<void>();
          held = Completer<void>();
          holdOn = null;
        });

        /// An uploader whose next upload of [holdOn] waits for [hold],
        /// once the connector has it.
        DuetUploader over(UiStateStore store) => DuetUploader(
              engine: engine,
              ui: store,
              secrets: secrets,
              clock: () => now,
              client: MockClient((request) async {
                requests.add(request);
                final sent = jsonDecode(request.body) as Map;
                if ((sent['account'] as Map)['key'] == holdOn) {
                  holdOn = null;
                  held.complete();
                  await hold.future;
                }
                return http.Response('{}', 200);
              }),
            );

        Future<String> inboxIdOf(String accountId) async =>
            (await engine.cachedFolders(accountId))
                .firstWhere((f) => f.role == FolderRole.inbox)
                .id;

        /// A message off the end of [accountId]'s Inbox.
        Future<void> oneGoneFrom(String accountId) async {
          final inbox = await inboxIdOf(accountId);
          final list = await engine.cachedMessages(inbox, limit: 500);
          await engine.deleteMessages([list.last.id]);
        }

        /// New mail in Personal's Inbox (Side's newest, moved there): its
        /// id there.
        Future<String> arrives() async {
          final side = await inboxIdOf('acct-side');
          final newest = (await engine.cachedMessages(side, limit: 1)).single;
          final moves = await engine.moveMessages(
              [newest.id], await inboxIdOf('acct-personal'));
          return moves.single.movedIds.single;
        }

        /// While the worker is held: new mail, sent by Send now, then
        /// deleted, so Personal's Inbox is as it was before. Its id.
        Future<String> meanwhile(Future<DuetResult> pass) async {
          await held.future;
          final m = await arrives();
          now = now.add(const Duration(seconds: 30));
          await over(app).run(force: true);
          await engine.deleteMessages([m]);
          hold.complete();
          await pass;
          return m;
        }

        /// Personal's uploads from the [from]th request on.
        List<Map<String, Object?>> personal(int from) => [
              for (var i = from; i < requests.length; i++)
                if ((body(i)['account'] as Map)['key'] == 'acct-personal')
                  body(i),
            ];

        test('the worker leaves alone the record of an account it did not '
            'send', () async {
          await app.writeString(
            UiStateKeys.duet,
            const DuetSettings(
              enabled: true,
              accounts: {'acct-personal', 'acct-side'},
            ).toJson(),
          );
          await over(app).run();
          now = now.add(const Duration(minutes: 6));
          await over(app).run();
          // Side has something for the worker to send, and it is held
          // there; Personal it leaves, as nothing changed.
          await oneGoneFrom('acct-side');
          now = now.add(const Duration(minutes: 6));
          holdOn = 'acct-side';
          final m = await meanwhile(over(worker).run());

          now = now.add(const Duration(minutes: 6));
          final from = requests.length;
          await over(app).run();
          expect(personal(from), hasLength(1),
              reason: 'the connector last took it with the new message');
          expect(personal(from).single['keep'] as List, isNot(contains(m)));
        });

        test('an account both passes sent goes again at the next pass',
            () async {
          await over(app).run();
          now = now.add(const Duration(minutes: 6));
          await over(app).run();
          // The worker sends Personal, and is held once the connector has
          // it; Send now's comes after, so the connector keeps that one.
          await oneGoneFrom('acct-personal');
          now = now.add(const Duration(minutes: 6));
          holdOn = 'acct-personal';
          final m = await meanwhile(over(worker).run());

          now = now.add(const Duration(minutes: 6));
          final from = requests.length;
          await over(app).run();
          expect(personal(from), hasLength(1),
              reason: 'which of the two it took last is not known');
          expect(personal(from).single['keep'] as List, isNot(contains(m)));
        });

        group('an account unticked meanwhile is still cleared (Duet review '
            '#6)', () {
          // Ron unticked Side and tapped Send now while the worker, which
          // had read his settings minutes before, was sending it. Send now
          // cleared Side, the worker's upload reached the connector after
          // that, and Send now then wrote back the record it had read at
          // its start, without Side, over the worker's: Side stayed on the
          // connector with nothing to say so, never to be cleared.
          setUp(() => app.writeString(
                UiStateKeys.duet,
                const DuetSettings(
                  enabled: true,
                  accounts: {'acct-personal', 'acct-side'},
                ).toJson(),
              ));

          /// Both accounts' newest all sent; then something of Side's for
          /// the worker to send, [newMail] or only a message gone from its
          /// Inbox. The worker's upload is held on its way while Ron
          /// unticks Side and taps Send now, whose pass clears Side and is
          /// held in turn, at Personal's upload, until the worker's has
          /// ended.
          Future<void> untickedMeanwhile({required bool newMail}) async {
            await keeping(app).run();
            now = now.add(const Duration(minutes: 6));
            await keeping(app).run();
            if (newMail) {
              final inbox = await inboxIdOf('acct-personal');
              final m = (await engine.cachedMessages(inbox, limit: 1)).single;
              await engine.moveMessages([m.id], await inboxIdOf('acct-side'));
            } else {
              await oneGoneFrom('acct-side');
            }
            now = now.add(const Duration(minutes: 6));
            // Its settings read as its pass begins, with Side ticked.
            worker = await _copy();
            final sending = _Stop('acct-side');
            final pass = keeping(worker, stops: [sending]).run();
            await sending.reached.future;
            expect(body(requests.length - 1)['messages'] as List,
                newMail ? hasLength(1) : isEmpty);

            await app.writeString(
              UiStateKeys.duet,
              const DuetSettings(enabled: true, accounts: {'acct-personal'})
                  .toJson(),
            );
            now = now.add(const Duration(seconds: 30));
            final sendNow = _Stop('acct-personal');
            final tapped = keeping(app, stops: [sendNow]).run(force: true);
            await sendNow.reached.future;
            expect(onConnector, isNot(contains('acct-side')),
                reason: 'cleared by Send now');

            sending.go.complete();
            await pass;
            expect(onConnector, contains('acct-side'),
                reason: "the worker's upload came after the clear");
            sendNow.go.complete();
            await tapped;
          }

          /// Side on the record, and cleared at the next pass.
          Future<void> stillCleared() async {
            expect(await recordIn(app), containsPair('acct-side', isEmpty),
                reason: 'nothing counted sent: the clear took what was');
            now = now.add(const Duration(minutes: 6));
            final from = requests.length;
            await keeping(app).run();
            expect(since(from).cleared, ['acct-side']);
            expect(onConnector, {'acct-personal'});
          }

          test("the worker's upload of Side with new mail", () async {
            await untickedMeanwhile(newMail: true);
            await stillCleared();
          });

          test("the worker's upload of Side with no new mail", () async {
            // Side's record is then as it was: only when it was last sent
            // tells the two apart.
            await untickedMeanwhile(newMail: false);
            await stillCleared();
          });

          test("unticked during the worker's mail check: its pass clears it",
              () async {
            await keeping(app).run();
            // The worker's copy, read as it began, before its mail check.
            worker = await _copy();
            await app.writeString(
              UiStateKeys.duet,
              const DuetSettings(enabled: true, accounts: {'acct-personal'})
                  .toJson(),
            );
            now = now.add(const Duration(minutes: 6));
            final from = requests.length;
            await keeping(worker).run();
            expect(since(from).cleared, ['acct-side']);
            expect(since(from).sent, ['acct-personal']);
            expect(onConnector, {'acct-personal'});
          });

          test('Duet switched off while the worker is sending', () async {
            await keeping(app).run();
            now = now.add(const Duration(minutes: 6));
            await keeping(app).run();
            await oneGoneFrom('acct-personal');
            await oneGoneFrom('acct-side');
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final sending = _Stop('acct-personal');
            final pass = keeping(worker, stops: [sending]).run();
            await sending.reached.future;

            // Switched off, and Send now: it clears both, and is held at
            // Side's clear until the worker's pass has ended.
            await app.writeString(
              UiStateKeys.duet,
              const DuetSettings(
                enabled: false,
                accounts: {'acct-personal', 'acct-side'},
              ).toJson(),
            );
            final off = requests.length;
            now = now.add(const Duration(seconds: 30));
            final clearing = _Stop('acct-side', clear: true);
            final tapped = keeping(app, stops: [clearing]).run(force: true);
            await clearing.reached.future;
            sending.go.complete();
            await pass;
            clearing.go.complete();
            await tapped;
            expect(since(off).sent, isEmpty,
                reason: 'nothing sent once switched off');

            // Personal reached the connector after its clear: the next
            // pass clears it.
            now = now.add(const Duration(minutes: 6));
            await keeping(app).run();
            expect(onConnector, isEmpty);
            expect(await recordIn(app), isEmpty);
          });
        });

        group('an upload and a clear that cross (Duet review #5, #6)', () {
          // A second read of the fixes: the record could still lose an
          // account the connector held, or count as sent mail a clear had
          // taken, when an upload and a clear crossed, or a pass was
          // stopped between them.
          const both = DuetSettings(
            enabled: true,
            accounts: {'acct-personal', 'acct-side'},
          );
          const personalOnly =
              DuetSettings(enabled: true, accounts: {'acct-personal'});

          Future<void> tick(DuetSettings settings) =>
              app.writeString(UiStateKeys.duet, settings.toJson());

          setUp(() => tick(both));

          /// Both accounts' newest all sent, by the app.
          Future<void> bothSent() async {
            await keeping(app).run();
            now = now.add(const Duration(minutes: 6));
            await keeping(app).run();
            expect(onConnector, {'acct-personal', 'acct-side'});
          }

          /// New mail in Side (Personal's newest, moved there, so
          /// Personal's Inbox changes too): its id there.
          Future<String> newInSide() async {
            final inbox = await inboxIdOf('acct-personal');
            final m = (await engine.cachedMessages(inbox, limit: 1)).single;
            final moves = await engine.moveMessages(
                [m.id], await inboxIdOf('acct-side'));
            return moves.single.movedIds.single;
          }

          /// The ids Side's uploads from the [from]th request on carried.
          Set<Object?> sentOfSide(int from) => {
                for (var i = from; i < requests.length; i++)
                  if (body(i)['clear'] != true &&
                      (body(i)['account'] as Map)['key'] == 'acct-side')
                    ...idsIn(i),
              };

          /// [n] passes of the app, six minutes apart.
          Future<void> passes(int n) async {
            for (var i = 0; i < n; i++) {
              now = now.add(const Duration(minutes: 6));
              await keeping(app).run();
            }
          }

          /// A third account, which comes after Side in a pass, ticked
          /// with the two and not yet sent: its id.
          Future<String> third() async {
            final orders = await engine.addOAuthAccount(
              displayName: 'Orders',
              emailAddress: 'orders@example.com',
              provider: MailProvider.outlook,
              token: OAuthToken(
                accessToken: 'a',
                refreshToken: 'r',
                expiresAt: DateTime.utc(2030),
              ),
            );
            await tick(DuetSettings(
              enabled: true,
              accounts: {'acct-personal', 'acct-side', orders.id},
            ));
            return orders.id;
          }

          /// The record without Side: the other pass's write landing just
          /// after this one's, from a read just before it (each reads the
          /// record and writes it back a moment later).
          Future<void> sideLost() async {
            final record = await recordIn(app)..remove('acct-side');
            await app.writeString(UiStateKeys.duetSent, jsonEncode(record));
          }

          test('a worker stopped once its upload reached the connector after '
              "Send now's clear: Side cleared again until none can come",
              () async {
            await bothSent();
            await oneGoneFrom('acct-side');
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final going = _Stop('acct-side', held: true);
            final stopped = keeping(worker, stops: [going]).run();
            addTearDown(() async {
              going.letGo();
              await stopped;
            });
            await going.reached.future;

            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            await keeping(app).run(force: true);
            expect(onConnector, {'acct-personal'});

            // The worker's upload reaches the connector after the clear,
            // and the worker is stopped before the answer comes.
            going.go.complete();
            await going.kept.future;
            expect(onConnector, contains('acct-side'));
            await passes(1);
            expect(onConnector, {'acct-personal'}, reason: 'cleared again');

            // Once no upload of it can still come, off the record.
            now = now.add(DuetUploader.inFlight);
            await keeping(app).run();
            expect(await recordIn(app), isNot(contains('acct-side')));
            final from = requests.length;
            await passes(1);
            expect(since(from).cleared, isEmpty);
          });

          test('an upload not answered in time may still reach the '
              'connector: Side unticked is cleared again while it may',
              () async {
            await bothSent();
            await oneGoneFrom('acct-side');
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final slow = _Stop('acct-side', lost: true);
            final late = await keeping(worker, stops: [slow]).run();
            expect(late.line, 'Could not reach the connector.');

            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            await keeping(app).run(force: true);
            expect(onConnector, {'acct-personal'});

            // The connector keeps it all the same, after the clear.
            slow.go.complete();
            await slow.kept.future;
            expect(onConnector, contains('acct-side'));
            await passes(1);
            expect(onConnector, {'acct-personal'}, reason: 'cleared again');
          });

          test('Side ticked again at once: mail the clear took after the '
              'worker sent it is not counted sent, and goes again', () async {
            await bothSent();
            final m = await newInSide();
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final first = _Stop('acct-personal');
            final going = _Stop('acct-side', held: true);
            final pass = keeping(worker, stops: [first, going]).run();
            await first.reached.future;

            // Unticked, and Send now, whose clear is on its way.
            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            final clearing = _Stop('acct-side', clear: true);
            final sendNow = keeping(app, stops: [clearing]).run(force: true);
            await clearing.reached.future;

            // Ticked again at once: the worker sends Side, m with it.
            await tick(both);
            first.go.complete();
            await going.reached.future;
            going.go.complete();
            await going.kept.future;
            expect(idsIn(requests.length - 1), contains(m));

            // The clear comes after it, and Send now ends before the
            // worker has its answer.
            clearing.go.complete();
            await sendNow;
            expect(onConnector, isNot(contains('acct-side')));
            going.answer.complete();
            await pass;
            expect((await recordIn(app))['acct-side'] as List,
                isNot(contains(m)),
                reason: 'the clear took it');
            final from = requests.length;
            await passes(2);
            expect(sentOfSide(from), contains(m));
          });

          test('an upload the connector gave way to a clear counts nothing, '
              'Send now stopped after its clear', () async {
            await bothSent();
            final m = await newInSide();
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final first = _Stop('acct-personal');
            final going = _Stop('acct-side', begun: true);
            final pass = keeping(worker, stops: [first, going]).run();
            await first.reached.future;

            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            final clearing = _Stop('acct-side', clear: true);
            final stopped = _Stop('acct-personal');
            final sendNow =
                keeping(app, stops: [clearing, stopped]).run(force: true);
            addTearDown(() async {
              stopped.letGo();
              await sendNow;
            });
            await clearing.reached.future;

            // Ticked again at once; the connector has begun the worker's
            // upload of Side when the clear comes.
            await tick(both);
            first.go.complete();
            await going.reached.future;
            clearing.go.complete();
            await stopped.reached.future;
            going.go.complete();
            await pass;
            expect(onConnector, isNot(contains('acct-side')),
                reason: 'given way to the clear');
            expect((await recordIn(app))['acct-side'] as List,
                isNot(contains(m)),
                reason: 'the connector kept none of it');
            final from = requests.length;
            await passes(2);
            expect(sentOfSide(from), contains(m));
          });

          test('an upload the clear took, answered after it, counts nothing, '
              'Send now stopped after its clear', () async {
            await bothSent();
            final m = await newInSide();
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final going = _Stop('acct-side', held: true);
            final pass = keeping(worker, stops: [going]).run();
            await going.reached.future;
            going.go.complete();
            await going.kept.future;
            expect(idsIn(requests.length - 1), contains(m));

            // Its answer held: Side unticked, and Send now clears it, and
            // is stopped after.
            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            final stopped = _Stop('acct-personal');
            final sendNow = keeping(app, stops: [stopped]).run(force: true);
            addTearDown(() async {
              stopped.letGo();
              await sendNow;
            });
            await stopped.reached.future;
            expect(onConnector, isNot(contains('acct-side')));

            await tick(both);
            going.answer.complete();
            await pass;
            expect((await recordIn(app))['acct-side'] as List,
                isNot(contains(m)),
                reason: 'the clear took it');
            final from = requests.length;
            await passes(2);
            expect(sentOfSide(from), contains(m));
          });

          test('a pass stopped after its clear: Side ticked again has its '
              'mail sent again', () async {
            await bothSent();
            await tick(personalOnly);
            await oneGoneFrom('acct-personal');
            now = now.add(const Duration(minutes: 6));
            final stopped = _Stop('acct-personal');
            final pass = keeping(app, stops: [stopped]).run();
            addTearDown(() async {
              stopped.letGo();
              await pass;
            });
            await stopped.reached.future;
            expect(onConnector, isNot(contains('acct-side')));

            await tick(both);
            final from = requests.length;
            await passes(1);
            expect(sentOfSide(from), hasLength(DuetUploader.perPass));
          });

          test('a cleared account comes off the record with its stamp',
              () async {
            await bothSent();
            await tick(personalOnly);
            await passes(1);
            expect(onConnector, {'acct-personal'});
            expect(await recordIn(app), isNot(contains('acct-side')));
            final stamps = jsonDecode(
                await app.readFresh(UiStateKeys.duetUploads) ?? '{}') as Map;
            expect(stamps.keys, ['acct-personal']);
          });

          test('Side lost from the record while its upload was on its way: '
              'put back as it is answered, with nothing counted', () async {
            await bothSent();
            final m = await newInSide();
            final orders = await third();
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final going = _Stop('acct-side', held: true);
            final killed = _Stop(orders);
            final pass = keeping(worker, stops: [going, killed]).run();
            addTearDown(() async {
              killed.letGo();
              await pass;
            });
            await going.reached.future;
            going.go.complete();
            await going.kept.future;
            expect(idsIn(requests.length - 1), contains(m));
            await sideLost();
            going.answer.complete();
            // Stopped at its next upload, before its pass ends.
            await killed.reached.future;
            expect(await recordIn(app), containsPair('acct-side', isEmpty),
                reason: 'a clear may have taken it');

            await tick(DuetSettings(
              enabled: true,
              accounts: {'acct-personal', orders},
            ));
            await passes(1);
            expect(onConnector, isNot(contains('acct-side')));
          });

          test('Side lost from the record after its answer: put back as the '
              'pass ends', () async {
            await bothSent();
            await newInSide();
            final orders = await third();
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final last = _Stop(orders);
            final pass = keeping(worker, stops: [last]).run();
            addTearDown(() async {
              last.letGo();
              await pass;
            });
            await last.reached.future;
            expect(onConnector, contains('acct-side'));
            await sideLost();
            last.go.complete();
            await pass;
            expect(await recordIn(app), contains('acct-side'));

            await tick(DuetSettings(
              enabled: true,
              accounts: {'acct-personal', orders},
            ));
            await passes(1);
            expect(onConnector, isNot(contains('acct-side')));
          });

          test('Side ticked again at once, the worker sending it after Send '
              "now's clear set out: what the clear took is not counted, Send "
              'now stopped once its clear is answered', () async {
            await bothSent();
            final m = await newInSide();
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final first = _Stop('acct-personal');
            final pass = keeping(worker, stops: [first]).run();
            await first.reached.future;

            // Unticked, and Send now: nothing of Side counted, and its
            // clear on its way.
            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            final clearing = _Stop('acct-side', clear: true);
            final stopped = _Stop('acct-personal');
            final sendNow =
                keeping(app, stops: [clearing, stopped]).run(force: true);
            addTearDown(() async {
              stopped.letGo();
              await sendNow;
            });
            await clearing.reached.future;

            // Ticked again at once: the worker sends Side, m with it, which
            // the connector keeps and the answer counts.
            await tick(both);
            final from = requests.length;
            first.go.complete();
            await pass;
            expect(sentOfSide(from), contains(m));
            expect((await recordIn(app))['acct-side'] as List, contains(m));

            // The clear comes after it, and Send now is stopped once it has
            // the clear's answer.
            clearing.go.complete();
            await stopped.reached.future;
            expect(onConnector, isNot(contains('acct-side')));
            expect((await recordIn(app))['acct-side'] as List,
                isNot(contains(m)),
                reason: 'the clear took it');
            final after = requests.length;
            await passes(2);
            expect(sentOfSide(after), contains(m));
          });

          test('an upload answered while another of the same account is on '
              'its way leaves that one pending: Side cleared again once it '
              'comes', () async {
            await bothSent();
            await oneGoneFrom('acct-side');
            now = now.add(const Duration(minutes: 6));
            // Send now sends Side, which the connector keeps; its answer
            // waits.
            final first = _Stop('acct-side', held: true);
            final sendNow = keeping(app, stops: [first]).run(force: true);
            await first.reached.future;
            first.go.complete();
            await first.kept.future;

            // At its next pass the worker sends Side too, and is stopped
            // before the connector has it, never to have its answer.
            now = now.add(const Duration(minutes: 6));
            worker = await _copy();
            final second = _Stop('acct-side', held: true);
            final stopped = keeping(worker, stops: [second]).run();
            addTearDown(() async {
              second.letGo();
              await stopped;
            });
            await second.reached.future;
            // Send now has its answer while the worker's is on its way.
            first.answer.complete();
            await sendNow;

            await tick(personalOnly);
            now = now.add(const Duration(seconds: 30));
            await keeping(app).run(force: true);
            expect(onConnector, {'acct-personal'});

            // The worker's upload reaches the connector after the clear.
            second.go.complete();
            await second.kept.future;
            expect(onConnector, contains('acct-side'));
            await passes(1);
            expect(onConnector, {'acct-personal'}, reason: 'cleared again');
          });
        });
      });
    });

    test('a key refused (401 or 403): routine passes send nothing with it '
        'until it is changed or Send now gets through (#10)', () async {
      const key = 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6';
      await switchOn(
          const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      status = 401;
      await uploader().run();
      expect(requests, hasLength(1));
      // Kept by a short hash, never the key.
      final kept = ui.readString(UiStateKeys.duetRefusedKey)!;
      expect(kept, isNot(contains('KEY1')));
      final mark = (jsonDecode(kept) as Map)['key'] as String;
      expect(mark, matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(mark,
          await DuetUploader.keyMark(key, DuetSettings.defaultServer));
      expect((await DuetUploader.trouble(ui, secrets))?.refused, isTrue);

      for (final after in [
        const Duration(minutes: 6),
        const Duration(hours: 2),
      ]) {
        now = now.add(after);
        expect((await uploader().run()).ran, isFalse);
      }
      expect(requests, hasLength(1), reason: 'the batch not sent again');

      // Send now still tries, and getting through ends it.
      status = 200;
      expect((await uploader().run(force: true)).ran, isTrue);
      expect(requests, hasLength(2));
      expect(ui.readString(UiStateKeys.duetRefusedKey), isNull);
      expect(await DuetUploader.trouble(ui, secrets), isNull);

      // A 403 is the key refused too.
      status = 403;
      now = now.add(const Duration(minutes: 6));
      final refused = await uploader().run(force: true);
      expect(refused.line, 'The connector does not take this upload key.');
      expect(await DuetUploader.keyRefused(ui, key), isTrue);
      expect(ui.readString(UiStateKeys.duetFailing), isNull,
          reason: 'no wait after it: it is not used at all');

      // The same key put in again: still refused. Another: tried at the
      // next pass.
      await uploader().keepKey(key);
      expect(await DuetUploader.keyRefused(ui, key), isTrue);
      await uploader().keepKey('ABCD-EFGH-JKMN-PQRS-TUVW-XYZ2');
      expect(ui.readString(UiStateKeys.duetRefusedKey), isNull);
      status = 200;
      now = now.add(const Duration(minutes: 6));
      final from = requests.length;
      expect((await uploader().run()).ran, isTrue);
      expect(requests.length, greaterThan(from));

      // Remove key forgets what was wrong: with no key nothing is sent.
      status = 401;
      await uploader().run(force: true);
      expect(await DuetUploader.trouble(ui, secrets), isNotNull);
      await uploader().removeKey();
      expect(await DuetUploader.trouble(ui, secrets), isNull);
    });

    test('a refused key is known as the connector reads it, and only at its '
        'address', () async {
      // The connector reads only the key's letters and digits, in
      // capitals; another address is another connector.
      const server = DuetSettings.defaultServer;
      final mark =
          await DuetUploader.keyMark('abcd-efgh-jkmn-pqrs-tuvw-xyz2', server);
      expect(
          await DuetUploader.keyMark('ABCD EFGH JKMN PQRS TUVW XYZ2', '$server/'),
          mark);
      expect(
          await DuetUploader.keyMark(
              'abcd-efgh-jkmn-pqrs-tuvw-xyz2', 'https://other.example'),
          isNot(mark));

      await switchOn(
          const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      status = 401;
      await uploader().run();
      // The same key put in again with no dashes, in small letters: still
      // the key refused.
      await uploader().keepKey('key1key2key3key4key5key6');
      expect(await DuetUploader.keyRefused(ui, 'key1key2key3key4key5key6'),
          isTrue);
      expect((await DuetUploader.trouble(ui, secrets))?.refused, isTrue);

      // The connector's address put right: sent to at the next pass, and
      // nothing refused there.
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(
          enabled: true,
          server: 'https://other.example',
          accounts: {'acct-personal'},
        ).toJson(),
      );
      expect(await DuetUploader.trouble(ui, secrets), isNull);
      status = 200;
      now = now.add(const Duration(minutes: 6));
      final from = requests.length;
      expect((await uploader().run()).ran, isTrue);
      expect(requests.length, greaterThan(from));
      expect(requests.last.url.host, 'other.example');
    });

    test('a connector failing: routine passes wait twice as long each time, '
        'up to an hour; Send now does not wait (#10)', () async {
      await switchOn(
          const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      Future<bool> pass(Duration after) async {
        now = now.add(after);
        return (await uploader().run()).ran;
      }

      status = 503;
      final began = now;
      expect((await uploader().run()).ran, isTrue);
      for (final (wait, failures) in [
        (const Duration(minutes: 10), 1),
        (const Duration(minutes: 20), 2),
        (const Duration(minutes: 40), 3),
        (const Duration(hours: 1), 4),
        (const Duration(hours: 1), 5),
      ]) {
        expect(await pass(wait - const Duration(minutes: 1)), isFalse,
            reason: 'after $failures failed');
        expect(await pass(const Duration(minutes: 1)), isTrue,
            reason: 'after $failures failed');
      }
      final trouble = (await DuetUploader.trouble(ui, secrets))!;
      expect((trouble.refused, trouble.since, trouble.status),
          (false, began, 503));

      // Send now does not wait; no connection is the same, with no status.
      final offline = DuetUploader(
        engine: engine,
        ui: ui,
        secrets: secrets,
        clock: () => now,
        client: MockClient((_) async => throw Exception('no network')),
      );
      expect((await offline.run(force: true)).ran, isTrue);
      expect((await DuetUploader.trouble(ui, secrets))?.status, isNull);
      expect((await DuetUploader.trouble(ui, secrets))?.since, began);

      // A request it would not take: said, waited after the same, and no
      // refused key.
      status = 413;
      now = now.add(const Duration(hours: 1));
      final large = await uploader().run();
      expect(large.line, 'The connector refused it (HTTP 413).');
      expect(ui.readString(UiStateKeys.duetRefusedKey), isNull);
      expect(await pass(const Duration(minutes: 59)), isFalse);

      // Through: the usual five minutes again.
      status = 200;
      expect(await pass(const Duration(minutes: 1)), isTrue);
      expect(await DuetUploader.trouble(ui, secrets), isNull);
      expect(await pass(const Duration(minutes: 5, seconds: 1)), isTrue);
    });

    test('the connector failing: its address put right, the next check does '
        'not wait', () async {
      await switchOn(
          const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      status = 503;
      await uploader().run();
      now = now.add(const Duration(minutes: 10));
      await uploader().run();
      expect((await DuetUploader.trouble(ui, secrets))?.status, 503);
      // Two failed: the next routine check waits twenty minutes.
      now = now.add(const Duration(minutes: 6));
      expect((await uploader().run()).ran, isFalse);

      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(
          enabled: true,
          server: 'https://other.example',
          accounts: {'acct-personal'},
        ).toJson(),
      );
      expect(await DuetUploader.trouble(ui, secrets), isNull,
          reason: 'nothing known yet of the connector there');
      status = 200;
      final from = requests.length;
      expect((await uploader().run()).ran, isTrue);
      expect(requests.length, greaterThan(from));
      expect(requests.last.url.host, 'other.example');

      // Failing there too: counted from one, so ten minutes.
      status = 503;
      now = now.add(const Duration(minutes: 6));
      await uploader().run();
      now = now.add(const Duration(minutes: 10));
      expect((await uploader().run()).ran, isTrue);
    });

    test('a refused key or no connection is said, and nothing counted sent',
        () async {
      await switchOn(const DuetSettings(enabled: true, accounts: {'acct-personal'}));
      status = 401;
      final refused = await uploader().run();
      expect(refused.line, 'The connector does not take this upload key.');
      status = 200;
      await uploader().run(force: true);
      expect((body(1)['messages'] as List), hasLength(DuetUploader.perPass),
          reason: 'the refused ones go again');

      final offline = DuetUploader(
        engine: engine,
        ui: ui,
        secrets: secrets,
        clock: () => now,
        client: MockClient((_) async => throw Exception('no network')),
      );
      expect((await offline.run(force: true)).line, 'Could not reach the connector.');
      final kept = jsonDecode(ui.readString(UiStateKeys.duetStatus)!) as Map;
      expect(kept['ok'], isFalse);
    });

    test('a pass under way as the connector address changes sends nothing '
        'more to the old one, and counts nothing sent (#20)', () async {
      await switchOn(const DuetSettings(
        enabled: true,
        server: 'https://old.example',
        accounts: {'acct-personal', 'acct-side'},
      ));
      final stop = _Stop('acct-personal');
      final going = keeping(ui, stops: [stop]).run();
      addTearDown(() async {
        stop.letGo();
        await going;
      });
      await stop.reached.future;
      // The Duet screen, meanwhile: the old connector cleared, the new
      // address kept, and the record the new connector's.
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(
          enabled: true,
          server: 'https://new.example',
          accounts: {'acct-personal', 'acct-side'},
        ).toJson(),
      );
      await uploader().forgetConnector();
      stop.letGo();
      await going;
      expect(since(0).sent, ['acct-personal'],
          reason: 'Projects not sent to the old connector');
      expect({for (final r in requests) r.url.host}, {'old.example'});
      expect((await recordIn(ui))['acct-personal'], isEmpty,
          reason: 'nothing counted sent: the next pass sends it all to the '
              'new one');
    });

    test('a pass that read the old address just before it changed counts '
        'nothing it left on the old connector (#20)', () async {
      // The Duet screen clears the old connector, then keeps the new
      // address and empties the record: a pass that read the address in
      // between sent to the old one, and counted those ids on the new
      // one's record, so they never went to the new one.
      late final _Between store;
      store = _Between(UiStateKeys.duet, 2, () async {
        await store.writeString(
          UiStateKeys.duet,
          const DuetSettings(
            enabled: true,
            server: 'https://new.example',
            accounts: {'acct-personal'},
          ).toJson(),
        );
        await uploader(store).forgetConnector();
      });
      await store.writeString(
        UiStateKeys.duet,
        const DuetSettings(
          enabled: true,
          server: 'https://old.example',
          accounts: {'acct-personal'},
        ).toJson(),
      );
      await secrets.writeSecret(
          DuetUploader.keyName, 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6');
      await uploader(store).run();
      expect([for (final r in requests) r.url.host], ['old.example']);
      expect((await recordIn(store))['acct-personal'] ?? const [], isEmpty,
          reason: 'nothing counted sent at the new address');

      await uploader(store).run(force: true);
      expect(requests.last.url.host, 'new.example');
      expect((body(1)['messages'] as List), hasLength(DuetUploader.perPass),
          reason: 'the newest all go to the new one');
    });

    test("what goes wrong is logged by its kind alone, never its text or a "
        "message's id, and the status line is the app's own sentence (#21)",
        () async {
      final logs = <String>[];
      final print = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) => logs.add('$message');
      addTearDown(() => debugPrint = print);
      final quoting = _QuotingEngine();
      engine = quoting;
      final inbox = await inboxOf('acct-personal');
      final newest = ([
        ...await engine.cachedMessages(inbox, limit: DuetUploader.keepIds),
      ]..sort((a, b) => b.date.compareTo(a.date)))
          .first;
      await switchOn(
          const DuetSettings(enabled: true, accounts: {'acct-personal'}));

      // One message's text would not load: the others go.
      quoting.noTextFor = newest.id;
      await uploader().run();
      final ids = [
        for (final m in (body(0)['messages'] as List).cast<Map>()) m['id'],
      ];
      expect(ids, isNot(contains(newest.id)));
      expect(ids, hasLength(DuetUploader.perPass - 1));

      // The pass stopped part way: said in the app's words.
      quoting.noFolders = true;
      final stopped = await uploader().run(force: true);
      expect(stopped.line, 'Something went wrong in MyEmail.');
      final kept = jsonDecode(ui.readString(UiStateKeys.duetStatus)!) as Map;
      expect((kept['line'], kept['ok']),
          ('Something went wrong in MyEmail.', false));

      final logged = logs.join('\n');
      expect(logged, contains('StateError'));
      for (final told in [newest.id, 'Lunch with Dana', 'dana@example.com']) {
        expect(logged, isNot(contains(told)));
      }
    });
  });

  group('Settings, Claude (Duet)', () {
    test('an account removed is unticked, with its shared mailboxes',
        () async {
      // Left ticked, the Settings row went on counting it, and nothing on
      // the screen could untick it: only accounts there now are listed.
      final engine = SampleMailEngine();
      final shared = await engine.addSharedMailbox(
        viaAccountId: 'acct-side',
        emailAddress: 'orders@example.com',
        displayName: 'Orders',
      );
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        DuetSettings(
          enabled: true,
          accounts: {'acct-personal', 'acct-side', shared.id},
          readOnce: {'acct-side'},
        ).toJson(),
      );
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        mailEngineProvider.overrideWithValue(engine),
      ]);
      addTearDown(c.dispose);
      await c.read(accountsProvider.future);
      expect(c.read(duetSettingsProvider).accounts, hasLength(3));

      await c.read(accountsProvider.notifier).remove('acct-side');

      const left = DuetSettings(enabled: true, accounts: {'acct-personal'});
      expect(c.read(duetSettingsProvider), left);
      expect(DuetSettings.fromJson(ui.readString(UiStateKeys.duet)), left,
          reason: 'kept where the background reads it');
    });

    testWidgets('switched on with a key and an account, Send now sends',
        (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      final hadco = (await tester.runAsync(() => engine.addOAuthAccount(
            displayName: 'Hadco',
            emailAddress: 'rdvir@hadco-metal.com',
            provider: MailProvider.outlook,
            token: OAuthToken(
              accessToken: 'a',
              refreshToken: 'r',
              expiresAt: DateTime.utc(2030),
            ),
          )))!;
      await tester.runAsync(() async {
        final folders = await engine.loadFolders('acct-personal');
        await engine.loadMessages(
            folders.firstWhere((f) => f.role == FolderRole.inbox).id);
      });
      final ui = MemoryUiStateStore();
      final secrets = MemoryCredentialStore();
      final requests = <http.Request>[];
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(engine),
        duetUploaderProvider.overrideWith((ref) => DuetUploader(
              engine: engine,
              ui: ui,
              secrets: secrets,
              client: MockClient((r) async {
                requests.add(r);
                return http.Response('{}', 200);
              }),
            )),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('duet-on')));
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      await tester.tap(find.byKey(const ValueKey('duet-account:acct-personal')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('duet-once:acct-personal')), findsOneWidget);
      expect(c.read(duetSettingsProvider).readOnce, isEmpty);

      await tester.ensureVisible(find.byKey(ValueKey('duet-account:${hadco.id}')));
      await tester.tap(find.byKey(ValueKey('duet-account:${hadco.id}')));
      await tester.pumpAndSettle();
      expect(c.read(duetSettingsProvider).readOnce, {hadco.id},
          reason: "Hadco's starts read-once");

      await tester.ensureVisible(find.byKey(const ValueKey('duet-send')));
      await tester.tap(find.byKey(const ValueKey('duet-send')));
      await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
      await tester.pumpAndSettle();

      expect(await tester.runAsync(() => secrets.readSecret(DuetUploader.keyName)),
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2',
          reason: 'kept by Send now');
      expect(requests, isNotEmpty);
      expect(find.byKey(const ValueKey('duet-status')), findsOneWidget);
      expect(find.textContaining('Sent'), findsOneWidget);
      expect(DuetSettings.fromJson(ui.readString(UiStateKeys.duet)).enabled, isTrue,
          reason: 'kept where the background reads it');
    });

    testWidgets("the worker's last pass is the one it says", (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      final app = await _copy();
      final worker = await _copy();
      await worker.writeString(
        UiStateKeys.duetStatus,
        jsonEncode({
          'at': DateTime(2026, 11, 14, 9, 5).toIso8601String(),
          'line': 'Sent 3 messages',
          'ok': true,
        }),
      );
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(app),
        credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();

      expect(find.textContaining('Sent 3 messages'), findsOneWidget);
    });

    testWidgets('a new upload key typed is used at the next pass, not hours '
        'later (#185)', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      // What the connector last took, it took under the old key.
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duetPosted,
        jsonEncode({
          'acct-personal': {
            'digest': 'x',
            'at': DateTime(2026, 11, 15, 9).toIso8601String(),
          },
        }),
      );
      final secrets = _HeldSecrets();
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();
      expect(ui.readString(UiStateKeys.duetPosted), isNotNull,
          reason: 'opening the screen forgets nothing');

      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      await tester.pumpAndSettle();
      expect(ui.readString(UiStateKeys.duetPosted), isNotNull,
          reason: 'kept on Done, not as it is typed');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(ui.readString(UiStateKeys.duetPosted), isNull);
      expect(await tester.runAsync(() => secrets.readSecret(DuetUploader.keyName)),
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');

      // Typed, and the screen closed: kept as it closes, and forgotten all
      // the same while the key is still being kept, with nothing thrown.
      await ui.writeString(UiStateKeys.duetPosted, '{}');
      secrets.gate = Completer<void>();
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'bcde-fghj-kmnp-qrst-uvwx-yz23');
      await tester.pumpWidget(const SizedBox());
      secrets.gate!.complete();
      await tester.pumpAndSettle();
      expect(ui.readString(UiStateKeys.duetPosted), isNull);
      expect(await tester.runAsync(() => secrets.readSecret(DuetUploader.keyName)),
          'bcde-fghj-kmnp-qrst-uvwx-yz23');
      expect(tester.takeException(), isNull);
    });

    /// The Duet screen with [key] kept and Personal on the record of what
    /// is on the connector, switched off: a clear waits for the next pass.
    /// The connector's requests go to [requests], answered by [answer].
    Future<(ProviderContainer, MemoryCredentialStore)> clearWaiting(
      WidgetTester tester, {
      required List<http.Request> requests,
      required Future<http.Response> Function() answer,
      MemoryCredentialStore? store,
    }) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: false, accounts: {'acct-personal'})
            .toJson(),
      );
      await ui.writeString(
          UiStateKeys.duetSent, jsonEncode({'acct-personal': ['m1']}));
      final secrets = store ?? MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(engine),
        duetUploaderProvider.overrideWith((ref) => DuetUploader(
              engine: engine,
              ui: ui,
              secrets: secrets,
              client: MockClient((r) async {
                requests.add(r);
                return answer();
              }),
            )),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();
      return (c, secrets);
    }

    Future<String?> keptKey(WidgetTester tester, CredentialStore secrets) =>
        tester.runAsync<String?>(() => secrets.readSecret(DuetUploader.keyName));

    testWidgets('the key field emptied keeps the key; Remove key clears '
        'what waits, then removes it (#8)', (tester) async {
      final requests = <http.Request>[];
      final (_, secrets) = await clearWaiting(
        tester,
        requests: requests,
        answer: () async => http.Response('{}', 200),
      );
      final field = find.byKey(const ValueKey('duet-key'));

      // Emptied, as to retype it: the key stays, and the screen says so.
      await tester.enterText(field, '');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(await keptKey(tester, secrets), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      expect(find.text('Your saved key stays until you tap Remove key.'),
          findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(await keptKey(tester, secrets), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2',
          reason: 'nor as the screen closes');
      expect(requests, isEmpty);
    });

    testWidgets('Remove key clears what waits first, while the key works, '
        'then removes it (#8)', (tester) async {
      final requests = <http.Request>[];
      final (_, secrets) = await clearWaiting(
        tester,
        requests: requests,
        answer: () async => http.Response('{}', 200),
      );
      await tester.tap(find.byKey(const ValueKey('duet-remove-key')));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();

      expect(requests, hasLength(1));
      final sent = jsonDecode(requests.single.body) as Map;
      expect((sent['clear'], (sent['account'] as Map)['key']),
          (true, 'acct-personal'));
      expect(requests.single.headers['X-MyEmail-Upload-Key'],
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      expect(await keptKey(tester, secrets), isNull);
      expect(find.text('Cleared from your connector, and the upload key '
          'removed.'), findsOneWidget);
      expect(find.byKey(const ValueKey('duet-remove-key')), findsNothing);
      expect(find.textContaining('Cleared from your connector ·'),
          findsOneWidget, reason: 'the status line too');
      expect(find.byKey(const ValueKey('duet-meetings-off')), findsOneWidget,
          reason: "Duet's meetings have no key now either");
    });

    testWidgets('a clear that cannot be done keeps the key, says why, and '
        'offers to remove it anyway (#8)', (tester) async {
      final requests = <http.Request>[];
      final (_, secrets) = await clearWaiting(
        tester,
        requests: requests,
        answer: () async => throw Exception('no network'),
      );
      await tester.tap(find.byKey(const ValueKey('duet-remove-key')));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
      expect(find.text('Remove the upload key?'), findsOneWidget);
      expect(
          find.text('Could not reach the connector. What was sent is still '
              'on your connector, and clearing it needs the key. Keep the '
              'key and try again later, or remove it anyway.'),
          findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('duet-remove-keep')));
      await tester.pumpAndSettle();
      expect(await keptKey(tester, secrets), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      expect(find.byKey(const ValueKey('duet-remove-key')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('duet-remove-key')));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('duet-remove-anyway')));
      await tester.pumpAndSettle();
      expect(await keptKey(tester, secrets), isNull);
      expect(find.text('Upload key removed. What was not cleared stays on '
          'your connector.'), findsOneWidget);
    });

    testWidgets('Send now waits for the kept key, and never puts nothing in '
        'its place (#9)', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'})
            .toJson(),
      );
      final secrets = _SlowSecrets();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      secrets.gate = Completer<void>();
      final requests = <http.Request>[];
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(engine),
        duetUploaderProvider.overrideWith((ref) => DuetUploader(
              engine: engine,
              ui: ui,
              secrets: secrets,
              client: MockClient((r) async {
                requests.add(r);
                return http.Response('{}', 200);
              }),
            )),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pump();

      // The kept key not read yet: Send now and Send everything again wait.
      final send = find.byKey(const ValueKey('duet-send'));
      final again = find.byKey(const ValueKey('duet-again'));
      ButtonStyleButton sendButton() => tester.widget<ButtonStyleButton>(send);
      expect(sendButton().onPressed, isNull);
      expect(tester.widget<TextButton>(again).onPressed, isNull);
      await tester.tap(send, warnIfMissed: false);
      await tester.pump();
      expect(requests, isEmpty);

      secrets.gate!.complete();
      secrets.gate = null;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();
      expect(sendButton().onPressed, isNotNull);
      expect(tester.widget<TextButton>(again).onPressed, isNotNull);
      expect(
          await tester.runAsync<String?>(
              () => secrets.readSecret(DuetUploader.keyName)),
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2',
          reason: 'the kept key still there');

      // The field emptied, then Send now: sent with the kept key, which
      // stays.
      await tester.enterText(find.byKey(const ValueKey('duet-key')), '');
      await tester.tap(send);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
      expect(requests, isNotEmpty);
      expect(requests.first.headers['X-MyEmail-Upload-Key'],
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      expect(
          await tester.runAsync<String?>(
              () => secrets.readSecret(DuetUploader.keyName)),
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
    });

    testWidgets('the Settings row says what is wrong in the place of what is '
        'sent, and the Duet screen what the checks do about it (#10)',
        (tester) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'})
            .toJson(),
      );
      final since = DateTime(2026, 12, 14, 9, 5);
      Future<void> failing(int? status) => ui.writeString(
            UiStateKeys.duetFailing,
            jsonEncode({
              'since': since.toIso8601String(),
              'failures': 2,
              'status': ?status,
            }),
          );
      await failing(null);
      final secrets = MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: SettingsScreen()),
      ));
      await tester.pumpAndSettle();
      String row() => tester
          .widgetList<Text>(find.descendant(
            of: find.ancestor(
              of: find.text('Claude (Duet)'),
              matching: find.byType(ListTile),
            ),
            matching: find.byType(Text),
          ))
          .last
          .data!;
      expect(row(), startsWith("The connector hasn't answered since "));
      expect(row(), contains('9:05'));

      // Changed while the Duet screen is open (a pass, or Send now there):
      // said on coming back.
      Future<void> duetScreen(Future<void> Function() meanwhile) async {
        await tester.tap(find.text('Claude (Duet)'));
        await tester.pumpAndSettle();
        await meanwhile();
        await tester.pageBack();
        await tester.pumpAndSettle();
      }

      await duetScreen(() async {
        expect(
            tester
                .widget<Text>(find.byKey(const ValueKey('duet-trouble')))
                .data,
            'Checks try again less often until the connector answers, up '
            'to once an hour. Send now tries at once.');
        await failing(503);
      });
      expect(row(),
          startsWith('The connector has answered with an error (503) since '));

      await duetScreen(() => DuetUploader.noteRefused(
          ui, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2', since));
      expect(row(), 'The connector refused the upload key');

      await duetScreen(() async {
        expect(
            tester
                .widget<Text>(find.byKey(const ValueKey('duet-trouble')))
                .data,
            "Checks don't send with this key, or ask for Duet's meetings, "
            'until you change it or Send now gets through.');
        await ui.writeString(UiStateKeys.duetRefusedKey, null);
        await ui.writeString(UiStateKeys.duetFailing, null);
      });
      expect(row(), 'One Inbox sent to your connector');
    });

    testWidgets('switched off, or no Inbox ticked, the Settings row says a '
        'clear whose last try failed is still waiting (#10)', (tester) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final ui = MemoryUiStateStore();
      // Personal on the connector, its clear tried and failed.
      await ui.writeString(
          UiStateKeys.duetSent, jsonEncode({'acct-personal': <String>[]}));
      await ui.writeString(
        UiStateKeys.duetFailing,
        jsonEncode({
          'since': DateTime(2026, 12, 14, 9, 5).toIso8601String(),
          'failures': 1,
        }),
      );
      // A key kept: with none, a clear waiting is not cleared either.
      final secrets = MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      Future<String> row(DuetSettings settings) async {
        await ui.writeString(UiStateKeys.duet, settings.toJson());
        final c = ProviderContainer(overrides: [
          uiStateStoreProvider.overrideWithValue(ui),
          credentialStoreProvider.overrideWithValue(secrets),
          mailEngineProvider.overrideWithValue(SampleMailEngine()),
        ]);
        addTearDown(c.dispose);
        // Settings opened afresh each time, as it reads them as it opens.
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: SettingsScreen()),
        ));
        await tester.pumpAndSettle();
        return tester
            .widgetList<Text>(find.descendant(
              of: find.ancestor(
                of: find.text('Claude (Duet)'),
                matching: find.byType(ListTile),
              ),
              matching: find.byType(Text),
            ))
            .last
            .data!;
      }

      const notYet = 'Off. Not yet cleared from your connector';
      expect(await row(const DuetSettings(accounts: {'acct-personal'})),
          notYet);
      expect(await row(const DuetSettings(enabled: true)), notYet);
      expect(
          await row(const DuetSettings(
              enabled: true, meetingsAccountId: 'acct-side')),
          'Meetings from Duet. Not yet cleared from your connector');
      // Still sent: no clear waits, and the failure itself is said.
      expect(
          await row(const DuetSettings(
              enabled: true, accounts: {'acct-personal'})),
          startsWith("The connector hasn't answered since "));

      // Cleared, or nothing failed: plain Off.
      await ui.writeString(UiStateKeys.duetFailing, null);
      expect(await row(const DuetSettings()), 'Off');
      await DuetUploader.noteRefused(ui, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2',
          DateTime(2026, 12, 14, 9, 5));
      await ui.writeString(UiStateKeys.duetSent, '{}');
      expect(await row(const DuetSettings()), 'Off');
    });

    testWidgets('the kept key typed again with other dashes or capitals is '
        'not a new key', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final ui = MemoryUiStateStore();
      await ui.writeString(UiStateKeys.duetPosted, '{}');
      final secrets = MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();

      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'ABCD EFGH JKMN PQRS TUVW XYZ2');
      await tester.pump();
      expect(find.textContaining('Saved when you tap Done'), findsNothing);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(ui.readString(UiStateKeys.duetPosted), '{}',
          reason: 'what the connector holds not forgotten for nothing');
      expect(
          await tester.runAsync<String?>(
              () => secrets.readSecret(DuetUploader.keyName)),
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
    });

    testWidgets('a new key typed, then Back: Settings reads what is wrong '
        'with the new key kept', (tester) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      await tester.runAsync(() async {
        final folders = await engine.loadFolders('acct-personal');
        await engine.loadMessages(
            folders.firstWhere((f) => f.role == FolderRole.inbox).id);
      });
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true, accounts: {'acct-personal'})
            .toJson(),
      );
      final secrets = MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      // A routine pass: the key refused.
      await tester.runAsync(() => DuetUploader(
            engine: engine,
            ui: ui,
            secrets: secrets,
            client: MockClient((_) async => http.Response('{}', 401)),
          ).run());
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(engine),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: SettingsScreen()),
      ));
      await tester.pumpAndSettle();
      String row() => tester
          .widgetList<Text>(find.descendant(
            of: find.ancestor(
              of: find.text('Claude (Duet)'),
              matching: find.byType(ListTile),
            ),
            matching: find.byType(Text),
          ))
          .last
          .data!;
      expect(row(), 'The connector refused the upload key');

      await tester.tap(find.text('Claude (Duet)'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'bcde-fghj-kmnp-qrst-uvwx-yz23');
      await tester.pump();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(DuetScreen), findsNothing);
      expect(row(), 'One Inbox sent to your connector');
      expect(
          await tester.runAsync<String?>(
              () => secrets.readSecret(DuetUploader.keyName)),
          'bcde-fghj-kmnp-qrst-uvwx-yz23');
    });

    testWidgets('a key typed is kept as the app leaves the front, which may '
        'never close the screen', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final secrets = MemoryCredentialStore();
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(MemoryUiStateStore()),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      await tester.pump();

      final binding = tester.binding;
      addTearDown(() {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pumpAndSettle();
      expect(
          await tester.runAsync<String?>(
              () => secrets.readSecret(DuetUploader.keyName)),
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      expect(find.byType(DuetScreen), findsOneWidget);
    });

    /// Settings, Claude (Duet) on with Personal ticked and a key kept, its
    /// connector answering [status] (as it is when asked), through Settings
    /// when [settings], or alone.
    Future<ProviderContainer> duetOn(
      WidgetTester tester, {
      required int Function() status,
      bool settings = false,
      MemoryCredentialStore? store,
      List<http.Request>? requests,
      String server = DuetSettings.defaultServer,
    }) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      await tester.runAsync(() async {
        final folders = await engine.loadFolders('acct-personal');
        await engine.loadMessages(
            folders.firstWhere((f) => f.role == FolderRole.inbox).id);
      });
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        DuetSettings(
          enabled: true,
          server: server,
          accounts: const {'acct-personal'},
        ).toJson(),
      );
      final secrets = store ?? MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(engine),
        duetUploaderProvider.overrideWith((ref) => DuetUploader(
              engine: engine,
              ui: ui,
              secrets: secrets,
              client: MockClient((r) async {
                requests?.add(r);
                return http.Response('{}', status());
              }),
            )),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
            home: settings ? const SettingsScreen() : const DuetScreen()),
      ));
      await tester.pumpAndSettle();
      return c;
    }

    Future<void> tapAndWait(WidgetTester tester, Finder button) async {
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pumpAndSettle();
    }

    testWidgets('Remove key while on, then switched off: not cleared, said '
        'here and in Settings, with what to do', (tester) async {
      await duetOn(tester, status: () => 200, settings: true);
      await tester.tap(find.text('Claude (Duet)'));
      await tester.pumpAndSettle();
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));

      await tapAndWait(tester, find.byKey(const ValueKey('duet-remove-key')));
      expect(
          find.text('Upload key removed. What was sent is still on your '
              'connector: to clear it, put the key back and switch Duet '
              'off.'),
          findsOneWidget);
      await tapAndWait(tester, find.byKey(const ValueKey('duet-on')));
      final line = find.byKey(const ValueKey('duet-not-cleared'));
      await tester.ensureVisible(line);
      expect(tester.widget<Text>(line).data,
          'Not yet cleared from your connector. Put the upload key back to '
          'clear it.');

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(
          find.descendant(
            of: find.ancestor(
              of: find.text('Claude (Duet)'),
              matching: find.byType(ListTile),
            ),
            matching: find.text('Off. Not yet cleared from your connector'),
          ),
          findsOneWidget);
    });

    testWidgets('switched off with a clear that failed, the Duet screen says '
        'what the checks do about it, and its footer is true',
        (tester) async {
      var status = 200;
      await duetOn(tester, status: () => status);
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      status = 503;
      await tapAndWait(tester, find.byKey(const ValueKey('duet-on')));
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      expect(find.textContaining('The connector refused it (HTTP 503).'),
          findsOneWidget);
      final line = find.byKey(const ValueKey('duet-trouble'));
      await tester.ensureVisible(line);
      expect(tester.widget<Text>(line).data,
          'Checks try again less often until the connector answers, up to '
          'once an hour. Send now tries at once.');
      expect(
          find.textContaining('While the connector refuses the key, checks '
              'leave it alone, and while it fails they try less often; Send '
              'now always tries at once.'),
          findsOneWidget);
    });

    testWidgets('a key half typed is not kept while the app is only '
        'inactive (the notification shade down)', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final secrets = MemoryCredentialStore();
      await secrets.writeSecret(
          DuetUploader.keyName, 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(MemoryUiStateStore()),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();
      Future<String?> kept() => tester.runAsync<String?>(
          () => secrets.readSecret(DuetUploader.keyName));
      final binding = tester.binding;
      addTearDown(() {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });

      await tester.enterText(find.byKey(const ValueKey('duet-key')), 'AB');
      await tester.pump();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pumpAndSettle();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(await kept(), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');

      // Typed in full, and the app left: kept.
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'bcde-fghj-kmnp-qrst-uvwx-yz23');
      await tester.pump();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pumpAndSettle();
      expect(await kept(), 'bcde-fghj-kmnp-qrst-uvwx-yz23');
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    });

    testWidgets('with nothing waiting, Remove key just removes it (#8)',
        (tester) async {
      final requests = <http.Request>[];
      final (c, secrets) = await clearWaiting(
        tester,
        requests: requests,
        answer: () async => http.Response('{}', 200),
      );
      c.read(duetSettingsProvider.notifier).setEnabled(true);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('duet-remove-key')));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      expect(await keptKey(tester, secrets), isNull);
      // Personal is still sent, so still on the connector: said, with what
      // to do.
      expect(
          find.text('Upload key removed. What was sent is still on your '
              'connector: to clear it, put the key back and switch Duet '
              'off.'),
          findsOneWidget);
    });

    testWidgets('Send now ends, and says why, when the phone will not read '
        'or keep the key (#18)', (tester) async {
      // Thrown, the Keystore's error left Send now spinning, and both
      // buttons off, until the screen was closed.
      final secrets = _FailingSecrets()..reads = true;
      final requests = <http.Request>[];
      await duetOn(tester,
          status: () => 200, store: secrets, requests: requests);
      final send = find.byKey(const ValueKey('duet-send'));
      ButtonStyleButton sendButton() => tester.widget<ButtonStyleButton>(send);
      expect(find.text(DuetUploader.keyNotRead), findsOneWidget,
          reason: 'said under the field as the screen opens');

      await tapAndWait(tester, send);
      expect(sendButton().onPressed, isNotNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(tester.widget<Text>(find.byKey(const ValueKey('duet-status'))).data,
          startsWith('The upload key could not be read. · '));
      expect(requests, isEmpty);

      // A new key typed that the phone will not keep: not sent with the
      // old one.
      secrets
        ..reads = false
        ..writes = true;
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'bcde-fghj-kmnp-qrst-uvwx-yz23');
      await tapAndWait(tester, send);
      expect(sendButton().onPressed, isNotNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('The upload key could not be saved.'), findsOneWidget);
      expect(requests, isEmpty);

      secrets.writes = false;
      await tapAndWait(tester, send);
      expect(requests, isNotEmpty);
      expect(requests.first.headers['X-MyEmail-Upload-Key'],
          'bcde-fghj-kmnp-qrst-uvwx-yz23');
      expect(find.text('The upload key could not be saved.'), findsNothing);
    });

    testWidgets('Remove key ends, and says why, when the phone will not read '
        'or remove the key (#18)', (tester) async {
      final requests = <http.Request>[];
      final secrets = _FailingSecrets();
      await clearWaiting(
        tester,
        requests: requests,
        answer: () async => http.Response('{}', 200),
        store: secrets,
      );
      final remove = find.byKey(const ValueKey('duet-remove-key'));
      final send = find.byKey(const ValueKey('duet-send'));

      secrets.reads = true;
      await tapAndWait(tester, remove);
      expect(
          find.text('The upload key could not be read. What was sent is '
              'still on your connector, and clearing it needs the key. Keep '
              'the key and try again later, or remove it anyway.'),
          findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('duet-remove-keep')));
      await tester.pumpAndSettle();
      expect(requests, isEmpty);
      expect(tester.widget<ButtonStyleButton>(send).onPressed, isNotNull);

      secrets
        ..reads = false
        ..deletes = true;
      await tapAndWait(tester, remove);
      expect(requests, hasLength(1), reason: 'cleared first, as ever');
      expect(find.text('The upload key could not be removed.'), findsOneWidget);
      expect(find.textContaining('Upload key removed'), findsNothing);
      expect(tester.widget<ButtonStyleButton>(send).onPressed, isNotNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(remove, findsOneWidget);
      expect(await keptKey(tester, secrets), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
    });

    testWidgets('the keyboard is told not to learn or offer the key, shown or '
        'hidden, nor to learn the address, which keeps its layout (#22)',
        (tester) async {
      await duetOn(tester, status: () => 200);
      /// What the keyboard was last told of the field it types in.
      Map<String, dynamic> told() => tester.testTextInput.setClientArgs!;
      void learnsNothing(String field, {bool suggests = false}) {
        expect(
          (
            told()['enableIMEPersonalizedLearning'],
            told()['autocorrect'],
            told()['enableSuggestions'],
          ),
          (false, false, suggests),
          reason: field,
        );
      }

      await tester.tap(find.byKey(const ValueKey('duet-key')));
      await tester.pump();
      expect(told()['obscureText'], isTrue);
      learnsNothing('the key, hidden');

      // Show the key: told again, as plain text.
      await tester.tap(find.byTooltip('Show the key'));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('duet-key')));
      await tester.pump();
      expect(told()['obscureText'], isFalse);
      learnsNothing('the key, shown');

      await tester.tap(find.byKey(const ValueKey('duet-server')));
      await tester.pump();
      expect(told()['inputType'], containsPair('name', 'TextInputType.url'));
      // Suggestions left on: off, Flutter's Android side asks for a
      // visible password's keyboard, not the one for addresses.
      learnsNothing('the address', suggests: true);
    });

    /// The connector's address as the background reads it.
    String savedServer(ProviderContainer c) => DuetSettings.fromJson(
            c.read(uiStateStoreProvider).readString(UiStateKeys.duet))
        .server;

    Future<void> settle(WidgetTester tester) async {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 300)));
      await tester.pumpAndSettle();
    }

    testWidgets('a connector address is kept on Done or Back, never as it is '
        'typed; the old connector is cleared first, and the new one sent '
        'everything (#20)', (tester) async {
      final requests = <http.Request>[];
      final c = await duetOn(tester,
          status: () => 200,
          settings: true,
          requests: requests,
          server: 'https://old.example');
      await tester.tap(find.text('Claude (Duet)'));
      await tester.pumpAndSettle();
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      expect({for (final r in requests) r.url.host}, {'old.example'});
      final address = find.byKey(const ValueKey('duet-server'));
      final pass = c.read(duetUploaderProvider);

      // A pass while it is typed: to the old address, never a host half
      // typed.
      await tester.enterText(address, 'https://ne');
      await tester.pump();
      await tester.runAsync(() => pass.run(force: true));
      expect(requests.last.url.host, 'old.example');
      expect(savedServer(c), 'https://old.example');

      // Not https: never kept.
      await tester.enterText(address, 'http://new.example');
      await tester.pump();
      expect(find.text('Not saved: the address must start with https://'),
          findsOneWidget);
      final before = requests.length;
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(savedServer(c), 'https://old.example');
      expect(requests, hasLength(before));

      // Done: the old connector cleared, with the key kept, and then the
      // new address kept, with nothing on it.
      await tester.enterText(address, 'https://new.example/');
      await tester.pump();
      expect(find.text('Saved when you tap Done or Send now, or go back.'),
          findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(requests, hasLength(before + 1));
      final clear = requests[before];
      final said = jsonDecode(clear.body) as Map;
      expect(
          (clear.url.host, said['clear'], (said['account'] as Map)['key']),
          ('old.example', true, 'acct-personal'));
      expect(clear.headers['X-MyEmail-Upload-Key'],
          'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      expect(savedServer(c), 'https://new.example');
      expect(
          await DuetUploader.accountsOnRecord(c.read(uiStateStoreProvider)),
          isEmpty);
      expect(find.textContaining('Cleared from your old connector ·'),
          findsOneWidget);

      // The next pass sends everything there (one at once: the last went
      // a moment ago).
      await tester.runAsync(() => pass.run(force: true));
      expect(requests.last.url.host, 'new.example');
      expect((jsonDecode(requests.last.body) as Map)['messages'] as List,
          hasLength(DuetUploader.perPass));

      // Back with another typed: kept before the screen closes, the one
      // before cleared first.
      await tester.enterText(address, 'https://third.example');
      await tester.pump();
      final atBack = requests.length;
      await tester.pageBack();
      await settle(tester);
      expect(find.byType(DuetScreen), findsNothing);
      expect(requests, hasLength(atBack + 1));
      expect(requests[atBack].url.host, 'new.example');
      expect((jsonDecode(requests[atBack].body) as Map)['clear'], isTrue);
      expect(savedServer(c), 'https://third.example');
    });

    testWidgets('an old connector that cannot be cleared: asked before the '
        'address changes, saying what stays there (#20)', (tester) async {
      var status = 200;
      final requests = <http.Request>[];
      final c = await duetOn(tester,
          status: () => status,
          requests: requests,
          server: 'https://old.example');
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      final address = find.byKey(const ValueKey('duet-server'));
      const asked = 'The connector refused it (HTTP 503). What was sent from '
          'Personal is still on the connector at https://old.example, and '
          'clearing it needs that address and the upload key. Keep the old '
          'address and try again later, or change it anyway: it then stays '
          'there.';
      status = 503;

      // Done: asked. Kept, the field says the old one again.
      await tester.enterText(address, 'https://new.example');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settle(tester);
      expect(find.text(asked), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('duet-address-keep')));
      await tester.pumpAndSettle();
      expect(savedServer(c), 'https://old.example');
      expect(tester.widget<TextField>(address).controller!.text,
          'https://old.example');

      // Send now with it typed again: asked again, and changed anyway.
      // The record is the new connector's, and it is sent everything.
      await tester.enterText(address, 'https://new.example');
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      expect(find.text(asked), findsOneWidget);
      status = 200;
      await tester.tap(find.byKey(const ValueKey('duet-address-anyway')));
      await settle(tester);
      expect(savedServer(c), 'https://new.example');
      expect(requests.last.url.host, 'new.example');
      expect((jsonDecode(requests.last.body) as Map)['messages'] as List,
          hasLength(DuetUploader.perPass));
      expect(
          tester
              .widget<ButtonStyleButton>(
                  find.byKey(const ValueKey('duet-send')))
              .onPressed,
          isNotNull);
    });

    testWidgets('an address half typed is never kept as the app leaves the '
        'front or the screen closes; Send now says why it sends nothing '
        '(#20)', (tester) async {
      // Any https host half typed counts as an address: kept as Ron went
      // to copy the rest of it, the working connector was cleared, and
      // the next pass sent the key and the mail to the half.
      final requests = <http.Request>[];
      final c = await duetOn(tester,
          status: () => 200,
          requests: requests,
          server: 'https://myemail-duet.example');
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      final address = find.byKey(const ValueKey('duet-server'));
      final before = requests.length;
      Future<Set<String>> onRecord() => DuetUploader.accountsOnRecord(
          c.read(uiStateStoreProvider));

      await tester.enterText(address, 'https://myemail-du');
      await tester.pump();
      expect(find.text('Saved when you tap Done or Send now, or go back.'),
          findsOneWidget);
      final binding = tester.binding;
      addTearDown(() {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(tester);
      expect(requests, hasLength(before), reason: 'nothing cleared');
      expect(savedServer(c), 'https://myemail-duet.example');
      expect(await tester.runAsync(onRecord), {'acct-personal'});
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(address).controller!.text,
          'https://myemail-du', reason: 'still there to finish');

      // Send now with no address in the field: nothing sent, and said.
      await tester.enterText(address, 'myemail-duet.example');
      await tapAndWait(tester, find.byKey(const ValueKey('duet-send')));
      expect(requests, hasLength(before));
      expect(
          find.text('Not sent: the connector address must start with '
              'https://'),
          findsOneWidget);

      // The screen closed with one half typed: not kept either.
      await tester.enterText(address, 'https://myemail-du');
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      expect(requests, hasLength(before));
      expect(savedServer(c), 'https://myemail-duet.example');
      expect(await tester.runAsync(onRecord), {'acct-personal'});
    });
  });
}

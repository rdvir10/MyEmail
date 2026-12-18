import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/data/account_store.dart';
import 'package:myemail/data/auth/oauth_token.dart';
import 'package:myemail/data/cache/cache_store.dart';
import 'package:myemail/data/credential_store.dart';
import 'package:myemail/data/imap/cached_imap_engine.dart';
import 'package:myemail/data/imap/imap_transport.dart';
import 'package:myemail/data/mail_engine.dart';
import 'package:myemail/data/notifications/mail_notifier.dart';
import 'package:myemail/data/sync/background_sync.dart';
import 'package:myemail/data/sync/new_mail_scan.dart';
import 'package:myemail/data/sync/sync_state_store.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/domain/sync_prefs.dart';

import 'fakes/fake_imap_transport.dart';

final _now = DateTime(2026, 9, 14, 9, 0);

MailMessage _msg(
  int uid, {
  bool isRead = false,
  DateTime? date,
  String subject = 'Subject',
}) =>
    MailMessage(
      id: 'a:INBOX#$uid',
      accountId: 'a',
      folderId: 'a:INBOX',
      uid: uid,
      subject: subject,
      from: const MailAddress(email: 'dana@example.com', name: 'Dana Levi'),
      to: const [MailAddress(email: 'me@example.com')],
      date: date ?? _now.subtract(const Duration(minutes: 5)),
      preview: 'Have a look',
      isRead: isRead,
    );

void main() {
  group('selectNotifiable', () {
    test('the first scan of a folder announces nothing', () {
      // Otherwise installing the app announces the whole inbox at once.
      final out = selectNotifiable(
        messages: [_msg(3), _msg(2), _msg(1)],
        watermark: null,
        now: _now,
      );
      expect(out, isEmpty);
    });

    test('only messages above the watermark', () {
      final out = selectNotifiable(
        messages: [_msg(5), _msg(4), _msg(3)],
        watermark: 3,
        now: _now,
      );
      expect(out.map((m) => m.uid), [5, 4]);
    });

    test('a message already read elsewhere is not announced', () {
      final out = selectNotifiable(
        messages: [_msg(5, isRead: true), _msg(4)],
        watermark: 3,
        now: _now,
      );
      expect(out.map((m) => m.uid), [4]);
    });

    test('a backlog after the phone was off is caught up, not announced', () {
      final out = selectNotifiable(
        messages: [
          _msg(5, date: _now.subtract(const Duration(days: 9))),
          _msg(4),
        ],
        watermark: 3,
        now: _now,
      );
      expect(out.map((m) => m.uid), [4]);
    });

    test('a renumbered folder announces nothing', () {
      // UIDVALIDITY changed: UIDs restarted low, so every cached message looks
      // new. Announcing them would mean the whole inbox arriving twice.
      final out = selectNotifiable(
        messages: [_msg(3), _msg(2), _msg(1)],
        watermark: 900,
        now: _now,
      );
      expect(out, isEmpty);
    });

    test('newest first', () {
      final out = selectNotifiable(
        messages: [_msg(7), _msg(9), _msg(8)],
        watermark: 6,
        now: _now,
      );
      expect(out.map((m) => m.uid), [9, 8, 7]);
    });

    test('an empty folder yields nothing rather than throwing', () {
      expect(
        selectNotifiable(messages: const [], watermark: 4, now: _now),
        isEmpty,
      );
    });
  });

  group('nextWatermark', () {
    test('an empty, never-scanned folder still gets a mark', () {
      // Without one its first delivered message counts as a first scan and is
      // swallowed.
      expect(nextWatermark(messages: const [], watermark: null), 0);
    });

    test('an empty folder keeps the mark it had', () {
      expect(nextWatermark(messages: const [], watermark: 12), 12);
    });

    test('follows the highest UID seen', () {
      expect(nextWatermark(messages: [_msg(9), _msg(8)], watermark: 4), 9);
    });

    test('follows UIDs downward after a renumber, so the mark gets back in step',
        () {
      expect(nextWatermark(messages: [_msg(3), _msg(2)], watermark: 900), 3);
    });

    test('moves past messages that were not announced', () {
      // Read, or too old: accounted for, and never reconsidered.
      expect(
        nextWatermark(messages: [_msg(9, isRead: true)], watermark: 4),
        9,
      );
    });
  });

  group('BackgroundSync', () {
    late FakeImapTransport server;
    late MemoryCacheStore cache;
    late MemorySyncStateStore state;
    late FakeMailNotifier notifier;
    late CachedImapEngine engine;

    setUp(() {
      server = FakeImapTransport();
      cache = MemoryCacheStore();
      state = MemorySyncStateStore(
        prefs: const SyncPrefs(mode: SyncMode.periodic),
      );
      notifier = FakeMailNotifier();
      engine = CachedImapEngine(
        accountStore: MemoryAccountStore(),
        credentialStore: MemoryCredentialStore(),
        cache: cache,
        transportFactory: (_, _) => server,
      );
      server.folder('INBOX', role: FolderRole.inbox);
      server.folder('Work');
    });

    BackgroundSync sync() => BackgroundSync(
          engine: engine,
          notifier: notifier,
          state: state,
          clock: () => _now,
        );

    Future<Account> addAccount() => engine.addAccount(
          displayName: 'Personal',
          emailAddress: 'me@example.com',
          provider: MailProvider.gmail,
          secret: 'abcdabcdabcdabcd',
        );

    void deliver({String? subject, bool isRead = false, String to = 'INBOX'}) {
      server.folder(to).deliver(
            subject: subject,
            date: _now.subtract(const Duration(minutes: 5)),
            isRead: isRead,
          );
    }

    test('narrowed to some accounts, passes the others by', () async {
      // Push's minute-by-minute pass: the accounts that cannot say when
      // mail arrives, and not the one that can.
      await addAccount();
      await engine.addAccount(
        displayName: 'Side',
        emailAddress: 'side@example.com',
        provider: MailProvider.gmail,
        secret: 'abcdabcdabcdabcd',
      );

      final report =
          await sync().run(only: (a) => a.displayName == 'Personal');

      expect(report.accounts, 1);
      expect(report.foldersScanned, 1);
    });

    test('with the folder list as saved, its server is not asked for it',
        () async {
      // A work mailbox's listing is several requests; asked every minute
      // for folders that seldom change, it was most of the pass.
      final account = await addAccount();
      await sync().run();
      server.calls.clear();
      deliver(subject: 'Between listings');

      final report = await sync().run(listFolders: false);

      expect(server.calls, isNot(contains('LIST')));
      expect(report.foldersScanned, 1, reason: 'the Inbox, as saved');
      expect(await cache.countMessages(account.id, 'INBOX'), 1);
    });

    group('a Microsoft account whose folders were listed lately', () {
      // The push worker runs beside the app for hours. The app, in front,
      // lists every account each minute; the worker walked each Microsoft
      // mailbox again every five, and Microsoft allows four requests at
      // once on a mailbox, the app's and the worker's together.
      Future<Account> addMicrosoft() => engine.addOAuthAccount(
            displayName: 'Hadco',
            emailAddress: 'ron@hadco.example',
            provider: MailProvider.outlook,
            token: OAuthToken(
              accessToken: 'access',
              refreshToken: 'refresh',
              expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
            ),
          );

      BackgroundSync listedAgo(Duration ago) => BackgroundSync(
            engine: engine,
            notifier: notifier,
            state: state,
            listedAt: (_) => _now.subtract(ago),
            clock: () => _now,
          );

      test('takes the list as written, and still syncs the Inbox', () async {
        final account = await addMicrosoft();
        server.calls.clear();
        deliver(subject: 'Between listings');

        final report =
            await listedAgo(const Duration(seconds: 40)).run();

        expect(server.calls, isNot(contains('LIST')));
        expect(report.foldersScanned, 1, reason: 'the Inbox, as written');
        expect(await cache.countMessages(account.id, 'INBOX'), 1);
      });

      test('walks as before where the list is older', () async {
        await addMicrosoft();
        server.calls.clear();

        await listedAgo(BackgroundSync.listedLately).run();

        expect(server.calls, contains('LIST'));
      });

      test('or dated ahead of now, a clock put back', () async {
        await addMicrosoft();
        server.calls.clear();

        await listedAgo(const Duration(minutes: -1)).run();

        expect(server.calls, contains('LIST'));
      });

      test('a Gmail account is listed as before', () async {
        await addAccount();
        server.calls.clear();

        await listedAgo(const Duration(seconds: 40)).run();

        expect(server.calls, contains('LIST'));
      });
    });

    test('with no folder list saved yet, asks for one all the same', () async {
      await addAccount();

      final report = await sync().run(listFolders: false);

      expect(server.calls, contains('LIST'));
      expect(report.foldersScanned, 1);
    });

    test('does nothing at all while sync is off', () async {
      state = MemorySyncStateStore(); // off is the default
      await addAccount();
      deliver();
      final report = await sync().run();
      expect(report.posted, 0);
      expect(notifier.batches, isEmpty);
      expect(state.watermarks, isEmpty,
          reason: 'a pass that does not run must not touch the marks either');
    });

    test('with notifications off it still syncs, just quietly', () async {
      // The whole reason these are two settings. Turning notifications off
      // must not stop the app keeping itself current.
      final account = await addAccount();
      deliver(subject: 'Before');
      await sync().run();
      await state.writePrefs(
        const SyncPrefs(mode: SyncMode.periodic, notify: false),
      );

      deliver(subject: 'Quietly');
      final report = await sync().run();

      expect(report.posted, 0);
      expect(notifier.posted, isEmpty);
      expect(report.foldersScanned, 1, reason: 'it still looked');
      expect(await cache.countMessages(account.id, 'INBOX'), 2,
          reason: 'and the new mail is on the device');
    });

    test('turning notifications on does not announce the backlog', () async {
      // The watermark moves whether or not anything was announced, so what
      // arrived during the quiet spell is accounted for, not queued up.
      await addAccount();
      await state.writePrefs(
        const SyncPrefs(mode: SyncMode.periodic, notify: false),
      );
      await sync().run();
      for (var i = 0; i < 5; i++) {
        deliver(subject: 'While quiet $i');
      }
      await sync().run();

      await state.writePrefs(const SyncPrefs(mode: SyncMode.periodic));
      final report = await sync().run();

      expect(report.posted, 0, reason: 'a backlog of five is not a welcome');
    });

    test('the first pass records where it got to and announces nothing',
        () async {
      await addAccount();
      deliver();
      deliver();

      final report = await sync().run();

      expect(report.posted, 0);
      expect(notifier.posted, isEmpty);
      expect(state.watermarks.values.single, 2);
    });

    test('mail arriving after the first pass is announced', () async {
      final account = await addAccount();
      deliver(subject: 'Old news');
      await sync().run();

      deliver(subject: 'Contract draft');
      final report = await sync().run();

      expect(report.posted, 1);
      expect(notifier.batches.single.account.id, account.id);
      expect(notifier.posted.single.title, 'someone@example.com',
          reason: 'the address stands in when the sender has no display name');
      expect(notifier.posted.single.body, contains('Contract draft'));
    });

    test('the same message is never announced twice', () async {
      await addAccount();
      await sync().run();
      deliver(subject: 'Once');

      await sync().run();
      await sync().run();

      expect(notifier.posted, hasLength(1));
    });

    test('only the Inbox is watched', () async {
      // Mail a server-side rule filed elsewhere was, by the user's own
      // instruction, not urgent.
      await addAccount();
      await sync().run();
      deliver(subject: 'Filed away', to: 'Work');

      final report = await sync().run();

      expect(report.foldersScanned, 1);
      expect(notifier.posted, isEmpty);
    });

    test('a muted account is synced but not announced', () async {
      final account = await addAccount();
      await sync().run();
      await state.writePrefs(
        const SyncPrefs(mode: SyncMode.periodic)
            .withAccountMuted(account.id, true),
      );

      deliver(subject: 'Quiet please');
      final report = await sync().run();

      expect(report.posted, 0);
      expect(notifier.posted, isEmpty);
      expect(report.foldersScanned, 1,
          reason: 'muted means unannounced, not unsynced');
    });

    test('one folder posts a capped number of notifications', () async {
      await addAccount();
      await sync().run();
      for (var i = 0; i < 12; i++) {
        deliver(subject: 'Digest $i');
      }

      final report = await sync().run();

      expect(report.posted, 5);
      // The mark still covers every message, so the eleven that were not
      // announced are not announced later either.
      expect(state.watermarks.values.single, 12);
    });

    // Android shows an app 50 notifications at most and refuses the rest
    // without a word. A Gmail Inbox's newsletters, left in the shade for
    // days, got there, and new mail stopped being announced at all.
    test("an account's rows are kept to a few, the oldest taken down as new "
        'mail comes', () async {
      await addAccount();
      await sync().run();
      var uid = 0;
      Future<void> pass(int arriving) async {
        for (var i = 0; i < arriving; i++) {
          uid++;
          server.folder('INBOX').deliver(
                subject: 'Newsletter $uid',
                date: _now.subtract(Duration(minutes: 60 - uid)),
              );
        }
        await sync().run();
      }

      await pass(4);
      await pass(4);
      expect(await notifier.shownMessageIds(), hasLength(8));
      expect(notifier.withdrawn, isEmpty, reason: 'room for all eight');

      await pass(4);

      final shown = await notifier.shownMessageIds();
      expect(shown, hasLength(8));
      int uidOf(String id) => int.parse(id.substring(id.lastIndexOf('#') + 1));
      expect(shown.map(uidOf), unorderedEquals([5, 6, 7, 8, 9, 10, 11, 12]));
      expect(notifier.withdrawn.map(uidOf), unorderedEquals([1, 2, 3, 4]));
    });

    // Snooze (#32): being told again is what it is for. A message comes
    // back to its old place, keeping its date, and the scan for new mail
    // leaves anything over two days old, or outside the newest thirty,
    // unsaid: one snoozed from Monday to Thursday came back without a word.
    test('snoozed mail brought back is announced whatever its date, once',
        () async {
      final account = await addAccount();
      server.folder('INBOX').deliver(
            subject: 'Last week',
            date: _now.subtract(const Duration(days: 7)),
          );
      deliver(subject: 'This morning');
      await sync().run();
      final inbox = await engine.loadMessages('${account.id}:INBOX');
      await engine.snooze([for (final m in inbox) m.id], DateTime(2000));

      final report = await sync().run();
      await sync().run();

      expect(
        [for (final n in notifier.posted) n.body.split('\n').first],
        unorderedEquals(['Last week', 'This morning']),
        reason: 'each once, and not again by the scan for new mail',
      );
      expect(report.posted, 2);
    });

    test('what the wake job announced, the pass after does not', () async {
      final account = await addAccount();
      await sync().run();
      deliver(subject: 'Later today');
      final message =
          (await engine.loadMessages('${account.id}:INBOX')).single;
      await engine.snooze([message.id], DateTime(2000));

      // The wake job, at the snooze's time.
      final woken = await engine.wakeSnoozedMail();
      expect(await sync().announceWoken(woken), 1);
      await sync().run();

      expect(notifier.posted, hasLength(1));
    });

    test('snoozed mail is announced though its Inbox is slow to sync',
        () async {
      // The move back is followed by a sync of the Inbox, which a move no
      // longer waits for. The wake does: the message is read from there to
      // be announced, and was not there yet.
      final slow = _SlowSelect()..folder('INBOX', role: FolderRole.inbox);
      server = slow;
      final account = await addAccount();
      await sync().run();
      deliver(subject: 'Later today');
      final message =
          (await engine.loadMessages('${account.id}:INBOX')).single;
      await engine.snooze([message.id], DateTime(2000));
      slow.slowly = 'INBOX';

      final woken = await engine.wakeSnoozedMail();

      expect(await sync().announceWoken(woken), 1);
    });

    test('nor once it has been swiped away', () async {
      // Back with a number above the Inbox's mark, and for Later today or
      // Tomorrow dated within two days: the scan took it for new mail, and
      // only its notification still showing kept it from saying so again.
      final account = await addAccount();
      await sync().run();
      deliver(subject: 'Later today');
      final message =
          (await engine.loadMessages('${account.id}:INBOX')).single;
      await engine.snooze([message.id], DateTime(2000));
      await sync().announceWoken(await engine.wakeSnoozedMail());

      await notifier.withdraw((_) => true);
      await sync().run();

      expect(notifier.posted, hasLength(1));
    });

    group('in the car', () {
      const reply = 'Noon it is.\n'
          '\n'
          'On Thu, 22 Oct 2026 at 10:00, Dana Levi <dana@example.com> '
          'wrote:\n'
          '> Lunch on Friday?\n';

      /// An account whose Inbox has had its first pass, and then one new
      /// message, a reply with the thread quoted under it.
      Future<Account> newReply() async {
        final account = await addAccount();
        await sync().run();
        server.folder('INBOX').deliver(
              subject: 'Re: Lunch',
              date: _now.subtract(const Duration(minutes: 5)),
              body: reply,
            );
        return account;
      }

      Iterable<String> bodiesRead() =>
          server.calls.where((c) => c.endsWith(' BODY'));

      test("new mail is given the car's form: who and to which account, "
          'and this message alone, read whole', () async {
        await newReply();
        notifier.car = true;

        final report = await sync().run();

        expect(report.posted, 1);
        final car = notifier.posted.single.car!;
        expect(car.from, 'someone@example.com to Personal');
        expect(car.parts, ['Re: Lunch\n\nNoon it is.']);
        expect(car.replyAll, isFalse);
        expect(bodiesRead(), hasLength(1));
        // What the phone shows of it is what it shows anywhere.
        expect(notifier.posted.single.title, 'someone@example.com');
        expect(notifier.posted.single.body, startsWith('Re: Lunch'));
      });

      test('out of the car it is as it was, and is not read for it',
          () async {
        await newReply();
        notifier.car = false;

        await sync().run();

        expect(notifier.posted.single.car, isNull);
        expect(bodiesRead(), isEmpty);
        expect(notifier.carAsked, 1, reason: 'asked as it is announced');
      });

      test('asked once a pass, however many folders have new mail, and '
          'again the next pass', () async {
        final account = await addAccount();
        await sync().run();
        final work = (await engine.loadFolders(account.id))
            .singleWhere((f) => f.name == 'Work');
        state.prefs = state.prefs.copyWith(watchedFolderIds: {work.id});
        await sync().run();
        deliver(subject: 'In the Inbox');
        deliver(subject: 'At work', to: 'Work');
        notifier.car = true;

        final one = sync();
        await one.run();

        expect(notifier.posted.map((n) => n.car), everyElement(isNotNull));
        expect(notifier.posted, hasLength(2));
        expect(notifier.carAsked, 1);

        deliver(subject: 'Later');
        await one.run();
        expect(notifier.carAsked, 2);
      });

      test('nothing is asked while there is nothing to announce', () async {
        await addAccount();
        notifier.car = true;
        await sync().run();
        await sync().run();

        expect(notifier.carAsked, 0);
      });

      test('switched off in Settings, the car is not asked at all',
          () async {
        await newReply();
        notifier.car = true;
        state.prefs = state.prefs.copyWith(car: false);

        await sync().run();

        expect(notifier.posted.single.car, isNull);
        expect(notifier.carAsked, 0);
        expect(bodiesRead(), isEmpty);
      });

      test('its reply goes to everyone where Settings says so', () async {
        await newReply();
        notifier.car = true;
        state.prefs = state.prefs.copyWith(carReplyAll: true);

        await sync().run();

        expect(notifier.posted.single.car!.replyAll, isTrue);
      });

      test('a message that cannot be read whole goes up all the same',
          () async {
        final bodiless = _NoBodies();
        server = bodiless;
        server.folder('INBOX', role: FolderRole.inbox);
        await newReply();
        notifier.car = true;

        final report = await sync().run();

        expect(report.posted, 1);
        expect(report.failures, isEmpty);
        expect(bodiless.asked, 1);
        expect(notifier.posted.single.car!.parts, ['Re: Lunch']);
      });

      test('one slow to read does not hold new mail back past its time',
          () async {
        final slow = _NoBodies(after: const Duration(milliseconds: 1500));
        server = slow;
        server.folder('INBOX', role: FolderRole.inbox);
        await newReply();
        server.folder('INBOX').deliver(
              subject: 'Another',
              date: _now.subtract(const Duration(minutes: 4)),
            );
        notifier.car = true;

        final spent = Stopwatch()..start();
        final report = await BackgroundSync(
          engine: engine,
          notifier: notifier,
          state: state,
          carReadWithin: const Duration(milliseconds: 60),
          clock: () => _now,
        ).run();

        expect(spent.elapsed, lessThan(const Duration(milliseconds: 1000)));
        expect(report.posted, 2);
        expect(slow.asked, 1,
            reason: 'the time is for the batch, not for each message');
        expect(
          {for (final n in notifier.posted) n.car!.parts.single},
          {'Re: Lunch', 'Another'},
        );
      });

      test('snoozed mail brought back is given it too', () async {
        final account = await newReply();
        final inbox = await engine.loadMessages('${account.id}:INBOX');
        notifier.car = true;

        final posted = await sync().announceWoken([inbox.first.id]);

        expect(posted, 1);
        expect(notifier.posted.single.car!.parts,
            ['Re: Lunch\n\nNoon it is.']);
      });
    });

    test('a message read before the pass ran is not announced', () async {
      await addAccount();
      await sync().run();
      deliver(subject: 'Already seen', isRead: true);

      final report = await sync().run();

      expect(report.posted, 0);
      expect(state.watermarks.values.single, 1);
    });

    test('a notifier that throws still leaves the mark moved', () async {
      // Otherwise the next pass finds the same mail and tries again forever.
      await addAccount();
      await sync().run();
      deliver(subject: 'Boom');

      final report = await BackgroundSync(
        engine: engine,
        notifier: _ThrowingNotifier(),
        state: state,
        clock: () => _now,
      ).run();

      expect(report.ok, isFalse);
      expect(state.watermarks.values.single, 1);
    });

    // In both places: listed second, the healthy account had already been
    // counted when the broken one threw, so a failure that ended the whole
    // pass went unnoticed.
    for (final brokenFirst in [true, false]) {
      test(
          'an unreachable account does not silence the other one, '
          'listed ${brokenFirst ? 'first' : 'second'}', () async {
        final good = FakeImapTransport()
          ..folder('INBOX', role: FolderRole.inbox);
        final bad = _BrokenTransport();
        engine = CachedImapEngine(
          accountStore: MemoryAccountStore(),
          credentialStore: MemoryCredentialStore(),
          cache: cache,
          transportFactory: (account, _) =>
              account.emailAddress.startsWith('me@') ? good : bad,
        );
        // The broken one is added with a transport that only fails later, so
        // the sign-in probe still passes.
        Future<void> addBroken() async {
          bad.failing = false;
          await engine.addAccount(
            displayName: 'Work',
            emailAddress: 'work@example.com',
            provider: MailProvider.gmail,
            secret: 'abcdabcdabcdabcd',
          );
          bad.failing = true;
        }

        if (brokenFirst) await addBroken();
        await addAccount();
        if (!brokenFirst) await addBroken();

        await sync().run();
        good.folder('INBOX').deliver(
              subject: 'Still arrives',
              date: _now.subtract(const Duration(minutes: 5)),
            );
        final report = await sync().run();

        expect(report.posted, 1);
        expect(report.foldersScanned, greaterThan(0));
        expect(report.failures, hasLength(1));
        expect(report.failures.single, contains('work@example.com'));
      });
    }
  });

  group('MailNotification', () {
    test('an id is stable for a message so a repeat updates rather than piles up',
        () {
      final a = MailNotification.forMessage(_msg(4));
      final b = MailNotification.forMessage(_msg(4));
      expect(a.id, b.id);
      expect(a.id, isNonNegative);
      expect(MailNotification.forMessage(_msg(5)).id, isNot(a.id));
    });

    test('a blank subject is labelled rather than shown empty', () {
      final n = MailNotification.forMessage(_msg(4, subject: '  '));
      expect(n.body, startsWith('(No subject)'));
    });

    test('the sender goes in the title and the message id in the payload', () {
      final n = MailNotification.forMessage(_msg(4));
      expect(n.title, 'Dana Levi');
      expect(n.payload, 'a:INBOX#4');
    });
  });

  group('SyncPrefs', () {
    test('round-trips through JSON', () {
      const prefs = SyncPrefs(
        mode: SyncMode.periodic,
        intervalMinutes: 60,
        mutedAccountIds: {'acct-1'},
      );
      expect(SyncPrefs.fromJson(prefs.toJson()), prefs);
    });

    test('reading new mail in the car is on from the start, its reply to '
        'the sender, and both are kept once changed', () {
      const prefs = SyncPrefs();
      expect(prefs.car, isTrue);
      expect(prefs.carReplyAll, isFalse);
      // Written before the car was thought of: as it starts.
      final old = SyncPrefs.fromJson({'mode': 'periodic', 'notify': true});
      expect(old.car, isTrue);
      expect(old.carReplyAll, isFalse);

      final changed = prefs.copyWith(car: false, carReplyAll: true);
      expect(changed, isNot(prefs));
      final back = SyncPrefs.fromJson(changed.toJson());
      expect(back.car, isFalse);
      expect(back.carReplyAll, isTrue);
      expect(back, changed);
      expect(
        SyncPrefs.fromJson(prefs.copyWith(carReplyAll: true).toJson()),
        prefs.copyWith(carReplyAll: true),
      );
      // Left as they start, nothing more is written than was.
      expect(prefs.toJson().keys, isNot(contains('car')));
      expect(prefs.toJson().keys, isNot(contains('carReplyAll')));
    });

    test('a malformed record falls back to the default rather than throwing',
        () {
      // It is read in a background isolate, where a throw is a silent death.
      expect(
        SyncPrefs.fromJson({'mode': 42, 'notify': 'yes please'}),
        const SyncPrefs(),
      );
    });

    test('the interval never goes below what Android will schedule', () {
      expect(
        const SyncPrefs(intervalMinutes: 1).interval,
        const Duration(minutes: 15),
      );
    });

    test('muting and unmuting one account leaves the others alone', () {
      const prefs = SyncPrefs(mutedAccountIds: {'a', 'b'});
      expect(prefs.withAccountMuted('c', true).mutedAccountIds, {'a', 'b', 'c'});
      expect(prefs.withAccountMuted('a', false).mutedAccountIds, {'b'});
    });

    test('a muted account is not notified even while notifications are on', () {
      const prefs =
          SyncPrefs(mode: SyncMode.periodic, mutedAccountIds: {'a'});
      expect(prefs.notifiesFor('a'), isFalse);
      expect(prefs.notifiesFor('b'), isTrue);
    });

    test('nothing is notified while sync is off, whatever the switch says', () {
      // There is no pass to find anything, so an on switch would be a lie.
      const prefs = SyncPrefs(mode: SyncMode.off, notify: true);
      expect(prefs.notifiesFor('b'), isFalse);
      expect(prefs.notifyIsIdle, isTrue,
          reason: 'and the screen has to say so');
    });

    test('the old one-switch shape upgrades to the two settings', () {
      // Whoever had it on wanted both halves; whoever had it off wanted
      // neither, and must not find a foreground service running.
      final wasOn = SyncPrefs.fromJson(
        {'enabled': true, 'mode': 'realtime', 'muted': <String>[]},
      );
      expect(wasOn.mode, SyncMode.realtime);
      expect(wasOn.notify, isTrue);

      final wasOff = SyncPrefs.fromJson({'enabled': false, 'mode': 'realtime'});
      expect(wasOff.mode, SyncMode.off);
    });
  });
}

class _ThrowingNotifier extends FakeMailNotifier {
  @override
  Future<void> showNewMail({
    required Account account,
    required folder,
    required List<MailNotification> notifications,
  }) async =>
      throw StateError('no notification channel');
}

/// A server that will not give a message's body: at once, or [after] a
/// while, as one on a poor line does.
class _NoBodies extends FakeImapTransport {
  _NoBodies({this.after});

  final Duration? after;
  int asked = 0;

  @override
  Future<MailBody> fetchBody(String path, int uid) async {
    asked++;
    if (after != null) await Future<void>.delayed(after!);
    throw StateError('no body to be had');
  }
}

/// Fails every call once [failing] is set, so a pass can be run against an
/// account whose credentials have gone stale.
class _BrokenTransport extends FakeImapTransport {
  bool failing = true;

  @override
  Future<List<RemoteFolder>> listFolders() async {
    if (failing) throw const AuthenticationFailed('app password revoked');
    return super.listFolders();
  }
}

/// Answers a SELECT of [slowly] a moment late, as a real server does.
class _SlowSelect extends FakeImapTransport {
  String? slowly;

  @override
  Future<FolderStatus> selectFolder(String path) async {
    if (path == slowly) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return super.selectFolder(path);
  }
}

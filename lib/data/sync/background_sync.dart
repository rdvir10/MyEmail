import 'package:flutter/foundation.dart' show debugPrint;

import '../../domain/account.dart';
import '../../domain/calendar_invite.dart';
import '../../domain/calendar_prefs.dart';
import '../../domain/folder_role.dart';
import '../../domain/mail_folder.dart';
import '../../domain/mail_message.dart';
import '../../domain/meeting_reply_filing.dart';
import '../../domain/message_move.dart' show MessageMove, PartialMove;
import '../../domain/sync_prefs.dart';
import '../notifications/mail_notifier.dart';
import '../mail_engine.dart';
import '../ui_state_store.dart';
import 'new_mail_scan.dart';
import 'sync_state_store.dart';

/// One background pass: sync the inboxes, announce what is genuinely new.
///
/// Written against [MailEngine] rather than against the IMAP layer, because
/// `loadMessages` already syncs the folder and then returns what the cache
/// holds. That means the pass gets the real sync, including the UIDVALIDITY
/// and CONDSTORE handling, without a second code path that could drift from
/// the one the UI uses — and it means this whole class can be tested against
/// the sample engine and a fake transport.
///
/// Only the Inbox is watched. Mail filed into a folder by a server-side rule
/// was, by the user's own instruction, not urgent; announcing it is how a mail
/// client becomes something you turn off.
class BackgroundSync {
  BackgroundSync({
    required this.engine,
    required this.notifier,
    required this.state,
    this.scanWindow = 30,
    this.maxPerFolder = 5,
    this.maxShownPerAccount = 8,
    this.inMeeting,
    this.replyFiling,
    this.filingWithin = const Duration(seconds: 20),
    this.carReadWithin = const Duration(seconds: 8),
    this.listedAt,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final MailEngine engine;
  final MailNotifier notifier;
  final SyncStateStore state;

  /// When each account's folder list was last written, by the app or a
  /// pass (FolderListStore.writtenAt); see [listedLately]. Null: never
  /// known, and every pass that lists folders asks the server.
  final DateTime? Function(String accountId)? listedAt;

  /// How recent a Microsoft account's folder list has to be for a pass
  /// to take it rather than walk the mailbox again.
  ///
  /// The app, while in front, lists every account each minute and after
  /// each pass; the push worker, running beside it for hours, walked each
  /// Microsoft mailbox again every five minutes, and Microsoft allows an
  /// app only four requests at once on a mailbox, the app's and the
  /// worker's together. A pass's own lists are mostly five minutes apart,
  /// so a list this recent is mostly the app's. Where it is a pass's own
  /// (push's full pass soon after another, when Gmail spoke), it is as
  /// good: two minutes old either way. The folders' mail is still synced
  /// from the server; only the walk is spared.
  static const listedLately = Duration(minutes: 2);

  /// Whether you are in a meeting at a time, from what the device kept of
  /// the calendars (`inMeetingFromKept`): new mail to an account quiet in
  /// meetings is posted silently in one (calendar idea #70). Asked once a
  /// pass, and only where an account is quiet in meetings. Null: never in
  /// one.
  final Future<bool> Function(DateTime now)? inMeeting;

  /// Settings, Calendar's choice for replies to your meetings (calendar
  /// idea #52), read once a pass: see [replyFilingIn]. Null: off.
  final ReplyFiling Function()? replyFiling;

  /// How long one folder's pass may spend reading meeting mail to see
  /// whether a reply goes, all of it together: past it the rest stay, and
  /// are announced. The Inbox's other new mail is announced before.
  final Duration filingWithin;

  /// How long one batch of new mail may spend having its messages read
  /// whole for the car, all of them together (see [_forCar]): past it the
  /// rest go up with the few words the list has. New mail is never kept
  /// back longer than this for it, and only while the phone is in a car.
  final Duration carReadWithin;

  /// How many of the newest messages one pass looks at. Larger than any
  /// plausible fifteen minutes of mail, small enough to be cheap on a phone
  /// that has just woken up.
  final int scanWindow;

  /// The most notifications one folder will post in one pass. A mailing-list
  /// digest arriving at 3am should not produce forty rows.
  final int maxPerFolder;

  /// The most rows of one account's mail left showing; past it the oldest
  /// come down as new ones go up. A row comes down by itself only as its
  /// mail is dealt with, and Android shows an app 50 notifications at most
  /// and refuses the rest without a word: new mail, and the report of a
  /// reply that could not be sent. Unread newsletters left in the shade for
  /// days got there. Eight for each of five accounts, with a summary each
  /// and push mode's own, leaves room for those reports.
  final int maxShownPerAccount;

  final DateTime Function() _clock;

  /// Returns how many notifications were posted. Never throws: this runs where
  /// nobody is watching, and a thrown exception is a pass that stops silently
  /// part-way through, leaving some accounts synced and others not.
  ///
  /// [only] narrows it to some accounts, and [listFolders] false takes each
  /// account's folders as last saved rather than asking its server, where
  /// any were saved: push's minute-by-minute pass (see `PushPassPlan`).
  Future<BackgroundSyncReport> run({
    bool Function(Account account)? only,
    bool listFolders = true,
  }) async {
    final prefs = await state.readPrefs();
    if (!prefs.syncs) return const BackgroundSyncReport();
    // A new pass: the car is asked about again. See [_inCar].
    _carAsked = null;
    // Changes made while a server was out of reach, sent before the sync,
    // so that what it reads is the mail as the person left it. Never
    // throws; see KeepsChangesForLater.
    if (engine case final KeepsChangesForLater keeps) {
      await keeps.sendWaitingChanges();
    }
    // Snoozed mail whose time has come, back in its folder first, and
    // announced: see [announceWoken]. Neither throws; see
    // MailEngine.wakeSnoozed.
    final announced = await announceWoken(
      await wakeSnoozedMail(engine),
      prefs: prefs,
    );

    final List<Account> accounts;
    try {
      accounts = [
        for (final a in await engine.loadAccounts())
          if (only == null || only(a)) a,
      ];
    } catch (e) {
      return BackgroundSyncReport(
        posted: announced,
        failures: ['accounts: $e'],
      );
    }

    var posted = announced;
    var scanned = 0;
    var unreachable = 0;
    final failures = <String>[];
    final synced = <String>{};
    final meetingMail = <String>{};
    final inMeetingNow = await _meetingOn(prefs, _clock());
    final filing = _replyFiling();

    for (final account in accounts) {
      try {
        // Every account is synced. Only some are announced: an account that
        // is muted, or notifications switched off entirely, still wants its
        // mail on the device and ready when the app is opened. That is the
        // whole reason these are two settings and not one.
        final announce = prefs.notifiesFor(account.id) &&
            !prefs.quietFor(account.id, _clock());
        final result = await _runAccount(
          account,
          announce: announce,
          // Quiet in a meeting posts silently; quiet by the clock, which
          // leaves it unannounced, wins.
          silently: announce &&
              inMeetingNow &&
              prefs.quietInMeetings(account.id),
          listFolders: listFolders,
          synced: synced,
          meetingMail: meetingMail,
          prefs: prefs,
          filing: filing,
        );
        posted += result.posted;
        scanned += result.scanned;
      } catch (e) {
        // One unreachable account must not stop the others: a stale app
        // password on a second mailbox would otherwise silence the first.
        failures.add('${account.emailAddress}: $e');
        if (e is ConnectionFailed) unreachable++;
      }
    }

    return BackgroundSyncReport(
      posted: posted,
      foldersScanned: scanned,
      failures: failures,
      accounts: accounts.length,
      unreachable: unreachable,
      synced: synced,
      meetingMail: meetingMail,
    );
  }

  /// [woken], snoozed mail just brought back ([wakeSnoozedMail]),
  /// announced: being told again is what a snooze is for. Answers how many
  /// were posted. Never throws.
  ///
  /// Under each account's own settings, notifications on, not muted, not
  /// in its quiet hours, the sender one it announces, but not the rules of
  /// the scan for new mail. A message comes back keeping its date, and the
  /// scan leaves anything over two days old, or outside the newest thirty,
  /// unsaid: one snoozed from Monday to Thursday came back without a word.
  /// Wherever it came back to, not only an Inbox: the snooze asked for it.
  ///
  /// Once, said or not, as new mail is: each is written down first, for
  /// the scan to leave out ([toldBackFor]). It comes back with a number
  /// above its folder's mark, and for Later today or Tomorrow it is dated
  /// within the scan's reach, so a pass after the wake job took it for new
  /// and announced it again once it had been swiped away. The mark is not
  /// moved past it: new mail numbered below it, not yet scanned, would be
  /// passed over.
  Future<int> announceWoken(List<String> woken, {SyncPrefs? prefs}) async {
    if (woken.isEmpty) return 0;
    var posted = 0;
    try {
      final rules = prefs ?? await state.readPrefs();
      // Called by itself, not from [run], this is the pass.
      if (prefs == null) _carAsked = null;
      // What is read whole for the car, kept for [_invite].
      final bodies = <String, MailBody?>{};
      final now = _clock();
      final inMeetingNow = await _meetingOn(rules, now);
      final accounts = {
        for (final a in await engine.loadAccounts()) a.id: a,
      };
      final byFolder = <String, List<MailMessage>>{};
      for (final id in woken) {
        final message = await engine.cachedMessage(id);
        if (message == null || message.isRead) continue;
        (byFolder[message.folderId] ??= []).add(message);
      }
      final told = await _toldBack();
      await state.writeToldBack({
        ...told,
        for (final messages in byFolder.values)
          for (final m in messages) m.id: now,
      });
      for (final MapEntry(key: folderId, value: messages)
          in byFolder.entries) {
        final account = accounts[messages.first.accountId];
        if (account == null ||
            !rules.notifiesFor(account.id) ||
            rules.quietFor(account.id, now)) {
          continue;
        }
        final folder = [
          for (final f in await engine.cachedFolders(account.id))
            if (f.id == folderId) f,
        ].firstOrNull;
        final said = [
          for (final m in messages)
            if (rules.announcesFrom(account.id, m.from.email)) m,
        ];
        if (folder == null || said.isEmpty) continue;
        final silently = inMeetingNow && rules.quietInMeetings(account.id);
        final chosen = said.take(maxPerFolder).toList();
        final car = await _forCar(rules, account, chosen, bodies: bodies);
        final batch = [
          for (final m in chosen)
            MailNotification.forMessage(
              m,
              invitation:
                  (await _invite(m, bodies: bodies))?.isRequest ?? false,
              silent: silently,
              car: car[m.id],
            ),
        ];
        await _makeRoom(account, batch);
        await notifier.showNewMail(
          account: account,
          folder: folder,
          notifications: batch,
        );
        posted += batch.length;
      }
    } catch (e) {
      debugPrint('[myemail] snoozed mail back, not announced: $e');
    }
    return posted;
  }

  Future<({int posted, int scanned})> _runAccount(
    Account account, {
    required bool announce,
    required bool listFolders,
    required Set<String> synced,
    required Set<String> meetingMail,
    bool silently = false,
    SyncPrefs prefs = const SyncPrefs(),
    ReplyFiling filing = ReplyFiling.off,
  }) async {
    final listedAgo = listFolders ? _listedLately(account) : null;
    final saved = listFolders && listedAgo == null
        ? const <MailFolder>[]
        : await engine.cachedFolders(account.id);
    if (listedAgo != null && saved.isNotEmpty) {
      debugPrint('[myemail] background: folders as listed '
          '${listedAgo.inSeconds}s ago, not walked again');
    }
    final folders =
        saved.isNotEmpty ? saved : await engine.loadFolders(account.id);
    // The Inboxes, and any folder chosen to be announced as well.
    final watched = [
      for (final f in folders)
        if (f.role == FolderRole.inbox || prefs.watchedFolderIds.contains(f.id))
          f,
    ];
    // Where replies to the account's meetings are filed (#52): its Deleted
    // Items, where it has one. An account with none would delete them for
    // good, so they stay.
    final deletedItems = filing == ReplyFiling.off
        ? null
        : folders.where((f) => f.role == FolderRole.deleted).firstOrNull;

    var posted = 0;
    for (final folder in watched) {
      posted += await _runFolder(
        account,
        folder,
        announce: announce,
        silently: silently,
        meetingMail: meetingMail,
        prefs: prefs,
        keep: (m) => prefs.announcesFrom(account.id, m.from.email),
        filing: folder.role == FolderRole.inbox && deletedItems != null
            ? (to: deletedItems, as: filing)
            : null,
      );
      synced.add(folder.id);
    }
    return (posted: posted, scanned: watched.length);
  }

  /// How long ago [account]'s folders were listed, where it is a Microsoft
  /// one listed within [listedLately]; null otherwise. Not Gmail's, whose
  /// listing is one cheap command.
  Duration? _listedLately(Account account) {
    if (account.provider != MailProvider.outlook) return null;
    final at = listedAt?.call(account.id);
    if (at == null) return null;
    final age = _clock().difference(at);
    // A time ahead of now says nothing about how old the list is.
    return age.isNegative || age >= listedLately ? null : age;
  }

  /// [meetingMail] has [account] added where the folder has new meeting
  /// mail that may have changed its calendar: see
  /// [BackgroundSyncReport.meetingMail]. What is announced is posted
  /// without a sound where [silently]: see [QuietRule.meetings]. Replies
  /// to the account's meetings go to [filing]'s folder as Settings,
  /// Calendar says, where it is given: see [_fileReplies].
  Future<int> _runFolder(
    Account account,
    MailFolder folder, {
    required bool announce,
    required Set<String> meetingMail,
    bool silently = false,
    SyncPrefs prefs = const SyncPrefs(),
    bool Function(MailMessage message)? keep,
    ({MailFolder to, ReplyFiling as})? filing,
  }) async {
    final messages = await engine.loadMessages(folder.id, limit: scanWindow);
    await _withdrawDealtWith(folder, messages);
    final watermark = await state.readWatermark(folder.id);

    final found = selectNotifiable(
      messages: messages,
      watermark: watermark,
      now: _clock(),
    );
    final fresh = [
      for (final m in found)
        if (keep == null || keep(m)) m,
    ];
    // Meeting mail new here, whoever it is from: a VIP or not, its meeting
    // is on the calendar all the same.
    final meetings = [
      for (final m in found)
        if (m.isMeeting) m,
    ];
    // Not snoozed mail announced as it came back (see announceWoken): one
    // dated within reach is new here too.
    if (fresh.isNotEmpty || meetings.isNotEmpty) {
      final told = await _toldBack();
      fresh.removeWhere((m) => told.containsKey(m.id));
      meetings.removeWhere((m) => told.containsKey(m.id));
    }

    // The mark moves whether or not anything was announced, and before the
    // notifier is touched. A notifier that throws must not leave the folder
    // ready to announce the same mail again on the next pass.
    final next = nextWatermark(messages: messages, watermark: watermark);
    if (next != null && next != watermark) {
      await state.writeWatermark(folder.id, next);
    }

    // The bodies of the meeting mail read here, by message id: read once,
    // whether to file it or to announce it. And what the meeting mail
    // announced turned out to be: the calendar part read to know an
    // invitation tells the rest too.
    final bodies = <String, MailBody?>{};
    final kinds = <String, CalendarInvite?>{};
    var posted = 0;
    Object? failed;
    StackTrace? failedAt;
    // After the mark: filing reads and moves, and nothing it does may leave
    // the folder ready to announce the same mail again. The Inbox's other
    // new mail is announced first, as it would have been: the reads may
    // take a while on a poor link, and must not hold it (#52's review).
    if (filing != null && meetings.isNotEmpty) {
      // What is announced is chosen as it always was, the first
      // [maxPerFolder] of the new mail in its order, meeting mail among it;
      // only then is its other mail posted first, and its meeting mail,
      // less what was filed, after the filing. Ordinary mail taking every
      // place first left an invitation among seven new unannounced.
      final chosen = fresh.take(maxPerFolder).toList();
      final ordinary = [
        for (final m in chosen)
          if (!m.isMeeting) m,
      ];
      fresh
        ..clear()
        ..addAll([
          for (final m in chosen)
            if (m.isMeeting) m,
        ]);
      if (announce && ordinary.isNotEmpty) {
        try {
          posted = await _post(
            account,
            folder,
            ordinary,
            silently: silently,
            prefs: prefs,
            bodies: bodies,
            kinds: kinds,
          );
        } catch (e, stack) {
          // Said once the filing is done, as the pass would have said it.
          failed = e;
          failedAt = stack;
        }
      }
      final filed = await _fileReplies(
        account,
        meetings,
        to: filing.to,
        filing: filing.as,
        bodies: bodies,
      );
      fresh.removeWhere((m) => filed.contains(m.id));
      meetings.removeWhere((m) => filed.contains(m.id));
    }

    // Counts and the folder's own name, nothing from any message: enough to
    // tell "nothing new" from "new but already read" from "muted" when a
    // notification that was expected does not arrive.
    debugPrint(
      '[myemail] pass ${folder.displayName} · ${account.displayName}: '
      '${messages.length} in window, ${messages.where((m) => !m.isRead).length} '
      'unread, mark $watermark→$next, ${fresh.length + posted} to announce, '
      'announce=$announce',
    );

    // Whether the meeting mail not filed may have changed its calendar:
    // what was announced, by what it was read to be; what was only read to
    // file it, the same; and what was not opened at all, which may be
    // anything. Asked before anything more is posted, which may throw: the
    // calendar is read whether or not the notifications go up.
    bool mayChange(MailMessage m) => mayChangeCalendar(kinds.containsKey(m.id)
        ? kinds[m.id]
        : bodies[m.id] == null
            ? null
            : CalendarInvite.parse(bodies[m.id]!.calendar ?? ''));

    // The mark moved either way, so turning notifications on later announces
    // what arrives next rather than everything that arrived while they were
    // off. A backlog of forty is not a welcome.
    final room = maxPerFolder - posted;
    if (!announce || fresh.isEmpty || room <= 0) {
      // Not opened to see what it is, unless it was to file it: that would
      // be asking its server for more than the pass did before. It may be
      // an answer, and its calendar is read all the same.
      if (meetings.any(mayChange)) meetingMail.add(account.id);
      if (failed != null) Error.throwWithStackTrace(failed, failedAt!);
      return posted;
    }

    final batch = fresh.take(room).toList();
    // Read for what the batch is, before the calendar is asked about.
    for (final m in batch) {
      if (m.isMeeting) kinds[m.id] = await _invite(m, bodies: bodies);
    }
    if (meetings.any(mayChange)) meetingMail.add(account.id);
    if (failed != null) Error.throwWithStackTrace(failed, failedAt!);
    return posted +
        await _post(
          account,
          folder,
          batch,
          silently: silently,
          prefs: prefs,
          bodies: bodies,
          kinds: kinds,
        );
  }

  /// [messages] announced, as one batch: an invitation's with Accept and
  /// Decline, what each meeting mail is kept in [kinds]. Answers how many
  /// went up. Throws as the notifier does.
  Future<int> _post(
    Account account,
    MailFolder folder,
    List<MailMessage> messages, {
    required bool silently,
    required SyncPrefs prefs,
    required Map<String, MailBody?> bodies,
    required Map<String, CalendarInvite?> kinds,
  }) async {
    final car = await _forCar(prefs, account, messages, bodies: bodies);
    final batch = <MailNotification>[];
    for (final m in messages) {
      final invite = kinds.containsKey(m.id)
          ? kinds[m.id]
          : await _invite(m, bodies: bodies);
      if (m.isMeeting) kinds[m.id] = invite;
      batch.add(MailNotification.forMessage(
        m,
        invitation: invite?.isRequest ?? false,
        silent: silently,
        car: car[m.id],
      ));
    }
    await _makeRoom(account, batch);
    await notifier.showNewMail(
      account: account,
      folder: folder,
      notifications: batch,
    );
    return batch.length;
  }

  /// [messages], about to be announced, as the car is given them, by
  /// message id: for each, who it is from and its own words to read out
  /// (see [CarForm]). Empty unless Settings has the car on and Android
  /// Auto has the phone on a car's screen, which is asked only from here,
  /// when there is mail to announce, and once a pass ([_inCar]): nowhere
  /// else is a message posted in the car's form, or read whole to be
  /// announced.
  ///
  /// In the car each message's body is read, since the few words the list
  /// has are not the message: one request to its server for each, which
  /// also keeps it, so it opens at once later. [carReadWithin] is all the
  /// batch may spend on it. One that could not be read in time, or at
  /// all, is given the list's few words; one in [bodies] is not read
  /// again, and one kept there as not read is not tried again. Each one
  /// read here is put in [bodies], so the pass does not ask for it again
  /// to see whether it is an invitation.
  ///
  /// Never throws: a message that cannot be made ready for the car goes up
  /// as it would anywhere else.
  Future<Map<String, CarForm>> _forCar(
    SyncPrefs prefs,
    Account account,
    List<MailMessage> messages, {
    required Map<String, MailBody?> bodies,
  }) async {
    if (!prefs.car || messages.isEmpty) return const {};
    if (!await _inCar()) return const {};
    final forms = <String, CarForm>{};
    final spent = Stopwatch()..start();
    var whole = 0;
    for (final m in messages) {
      var body = bodies[m.id];
      final left = carReadWithin - spent.elapsed;
      if (body == null && !bodies.containsKey(m.id) && left > Duration.zero) {
        try {
          body = await engine.loadMessageBody(m.id).timeout(left);
          bodies[m.id] = body;
        } catch (e) {
          // Its kind alone: the error's text may carry the message's.
          debugPrint('[myemail] car: a message not read whole: '
              '${e.runtimeType}');
        }
      }
      if (body != null) whole++;
      try {
        forms[m.id] = CarForm.forMessage(
          m,
          account,
          body: body,
          replyAll: prefs.carReplyAll,
        );
      } catch (e) {
        debugPrint('[myemail] car: a message not made ready: '
            '${e.runtimeType}');
      }
    }
    debugPrint('[myemail] car: ${forms.length} of ${messages.length} to '
        'read out, $whole whole, ${spent.elapsedMilliseconds} ms');
    return forms;
  }

  /// The answer of [_inCar] for the pass under way.
  Future<bool>? _carAsked;

  /// Whether Android Auto has the phone on a car's screen: asked of the
  /// notifier the first time a pass has mail to announce, and that answer
  /// kept for the rest of the pass. A pass with mail in three folders
  /// asked three times, and each is a question to another app. Never
  /// throws: where it cannot be told, not in a car.
  Future<bool> _inCar() => _carAsked ??= () async {
        try {
          final car = await notifier.inCar();
          // Said, with nothing of the mail, so a drive where nothing came
          // up on the car's screen can be told from one with no new mail.
          if (!car) {
            debugPrint(
                '[myemail] car: not connected, new mail as on the phone');
          }
          return car;
        } catch (e) {
          debugPrint('[myemail] car: could not tell whether connected: '
              '${e.runtimeType}');
          return false;
        }
      }();

  /// [replyFiling] asked, or off where it is not given or cannot say.
  ReplyFiling _replyFiling() {
    try {
      return replyFiling?.call() ?? ReplyFiling.off;
    } catch (e) {
      debugPrint('[myemail] could not tell how replies are filed: $e');
      return ReplyFiling.off;
    }
  }

  /// Whether you are in a meeting at [now], for the accounts quiet in one:
  /// asked of [inMeeting] only where an account in [prefs] is, so a pass
  /// for anyone else reads nothing more than it did. False where it
  /// cannot be told.
  Future<bool> _meetingOn(SyncPrefs prefs, DateTime now) async {
    final asks = inMeeting;
    if (asks == null || !prefs.quiet.values.any((r) => r.meetings)) {
      return false;
    }
    try {
      return await asks(now);
    } catch (e) {
      debugPrint('[myemail] could not tell whether a meeting is on: $e');
      return false;
    }
  }

  /// How long snoozed mail announced as it came back is kept from the scan
  /// for new mail: the two days it announces mail for ([defaultMaxAge]),
  /// and one more for a sender's clock.
  static const toldBackFor = Duration(days: 3);

  /// The snoozed mail announced as it came back within [toldBackFor], or
  /// none where that cannot be read.
  Future<Map<String, DateTime>> _toldBack() async {
    final since = _clock().subtract(toldBackFor);
    try {
      return {
        for (final MapEntry(:key, :value)
            in (await state.readToldBack()).entries)
          if (value.isAfter(since)) key: value,
      };
    } catch (e) {
      debugPrint('[myemail] could not read the snoozed mail announced: $e');
      return {};
    }
  }

  /// How long a pass waits for an invitation's body before announcing it
  /// as mail like any other.
  static const invitationReadFor = Duration(seconds: 15);

  /// [message]'s calendar part, where it is meeting mail being announced:
  /// a request is an invitation to answer, so its notification has Accept
  /// and Decline, not a cancellation or someone's answer. The header
  /// cannot say which, so the body is read, and kept, which also opens it
  /// sooner. Null for other mail, and where it cannot be told.
  Future<CalendarInvite?> _invite(
    MailMessage message, {
    Map<String, MailBody?>? bodies,
  }) async {
    if (!message.isMeeting) return null;
    if (bodies != null && bodies.containsKey(message.id)) {
      final body = bodies[message.id];
      return body == null ? null : CalendarInvite.parse(body.calendar ?? '');
    }
    try {
      final body =
          await engine.loadMessageBody(message.id).timeout(invitationReadFor);
      // Kept for the car, which reads the message out: see [_forCar].
      bodies?[message.id] = body;
      return CalendarInvite.parse(body.calendar ?? '');
    } catch (e) {
      debugPrint('[myemail] could not tell whether an invitation: $e');
      return null;
    }
  }

  /// The most meeting mail one folder's pass opens to see whether it is a
  /// reply to file: each is a request or two to its server, and one that
  /// does not answer holds the pass for [invitationReadFor]. Any past it
  /// stay, and are announced as they would be.
  static const repliesReadAtMost = 10;

  /// Replies to [account]'s meetings among [meetings], new in its Inbox,
  /// with nothing written in them, moved into [to], its Deleted Items, as
  /// [filing] says (calendar idea #52); answers the ids of those that went,
  /// which are not announced. The rest stay where they are, and are
  /// announced as any mail is. See [whyReplyStays] for which go. Each body
  /// read is kept in [bodies], so one announced is not read twice.
  ///
  /// The reads have [filingWithin] in all: past it the rest are not read,
  /// and stay, kept in [bodies] as not read so they are not read again to
  /// be announced.
  ///
  /// Moved rather than deleted, so that a folder taken for Deleted Items
  /// could never mean a delete for good; then marked read where they went,
  /// by the ids the move answers with, so Deleted Items does not count
  /// them in Outlook: never before the move, nor for a move kept for later
  /// or one that named no id, and a mark that fails leaves one unread
  /// there, which is no harm. There is no Undo, as nobody pressed
  /// anything: each is in Deleted Items, from where Move puts it back.
  /// Never throws: one that could not be read or moved stays in the Inbox.
  Future<Set<String>> _fileReplies(
    Account account,
    List<MailMessage> meetings, {
    required MailFolder to,
    required ReplyFiling filing,
    required Map<String, MailBody?> bodies,
  }) async {
    final going = <String>[];
    // Why each that stays stays, counted, for the log: nothing of the
    // messages themselves.
    final kept = <String, int>{};
    var filed = const <String>{};
    final reading = Stopwatch()..start();
    try {
      for (final m in meetings.take(repliesReadAtMost)) {
        final left = filingWithin - reading.elapsed;
        if (left <= Duration.zero) {
          bodies[m.id] = null;
          kept['not read in time'] = (kept['not read in time'] ?? 0) + 1;
          continue;
        }
        MailBody? body;
        try {
          body = await engine
              .loadMessageBody(m.id)
              .timeout(left < invitationReadFor ? left : invitationReadFor);
        } catch (e) {
          debugPrint('[myemail] could not read meeting mail: $e');
        }
        bodies[m.id] = body;
        final why = body == null
            ? 'not read'
            : whyReplyStays(m, body,
                filing: filing, ownAddress: account.emailAddress);
        if (why == null) {
          going.add(m.id);
        } else {
          kept[why] = (kept[why] ?? 0) + 1;
        }
      }
      if (meetings.length > repliesReadAtMost) {
        kept['not read, too many'] = meetings.length - repliesReadAtMost;
        for (final m in meetings.skip(repliesReadAtMost)) {
          bodies[m.id] = null;
        }
      }
      if (going.isNotEmpty) {
        final moves = await engine.moveMessages(going, to.id);
        filed = going.toSet();
        await _markRead(moves);
      }
    } on PartialMove catch (part) {
      filed = {
        for (final id in part.moved)
          if (going.contains(id)) id,
      };
      await _markRead(part.done);
    } catch (e) {
      debugPrint('[myemail] replies to meetings not filed: $e');
    }
    if (going.isNotEmpty || kept.isNotEmpty) {
      final said = [
        for (final MapEntry(:key, :value) in kept.entries) '$value $key',
      ];
      debugPrint('[myemail] replies to meetings · ${account.displayName}: '
          '${filed.length} of ${going.length} to Deleted Items; kept '
          '${said.isEmpty ? 'none' : said.join(', ')}');
    }
    return filed;
  }

  /// What [moves] filed, marked read where it went: by the ids each move
  /// answers with, and not for one kept for later. Never throws.
  Future<void> _markRead(List<MessageMove> moves) async {
    final ids = [
      for (final move in moves)
        if (!move.isWaiting) ...move.movedIds,
    ];
    if (ids.isEmpty) return;
    try {
      await engine.setMessagesRead(ids, true);
    } catch (e) {
      debugPrint('[myemail] replies filed, not marked read: $e');
    }
  }

  /// Take down the oldest of [account]'s rows that [batch] would put over
  /// [maxShownPerAccount], before it goes up: posted first, it could be
  /// what Android refuses. Oldest by the message's date, and one the cache
  /// no longer has before any.
  Future<void> _makeRoom(
    Account account,
    List<MailNotification> batch,
  ) async {
    try {
      final coming = {for (final n in batch) n.payload};
      // Every message id starts with its folder's, which starts with the
      // account's (MailFolder.idFor).
      final own = MailFolder.idFor(account.id, '');
      final shown = [
        for (final id in await notifier.shownMessageIds())
          if (id.startsWith(own) && !coming.contains(id)) id,
      ];
      final over = shown.length + coming.length - maxShownPerAccount;
      if (over <= 0) return;
      final dated = [
        for (final id in shown)
          (id: id, date: (await engine.cachedMessage(id))?.date),
      ];
      final never = DateTime.fromMillisecondsSinceEpoch(0);
      dated.sort((a, b) => (a.date ?? never).compareTo(b.date ?? never));
      final oldest = {for (final d in dated.take(over)) d.id};
      await notifier.withdraw(oldest.contains);
    } catch (e) {
      // Posted all the same: a row too many is better than new mail unsaid.
      debugPrint('[myemail] could not make room for new mail: $e');
    }
  }

  /// Take down the notifications of mail in [folder] that has been read, or
  /// has gone, since it was announced: dealt with on another device, say,
  /// or in the app while this worker was not the one doing it. Left up,
  /// their buttons act on mail that is no longer there.
  ///
  /// [window] is the folder as just synced. A notified message outside it
  /// is looked up in the cache, where a sync has already dropped anything
  /// deleted or moved away.
  Future<void> _withdrawDealtWith(
    MailFolder folder,
    List<MailMessage> window,
  ) async {
    try {
      final byId = {for (final m in window) m.id: m};
      final dealtWith = <String>{};
      for (final id in await notifier.shownMessageIds()) {
        if (id.lastIndexOf('#') < 0 ||
            id.substring(0, id.lastIndexOf('#')) != folder.id) {
          continue;
        }
        final message = byId[id] ?? await engine.cachedMessage(id);
        if (message == null || message.isRead) dealtWith.add(id);
      }
      if (dealtWith.isNotEmpty) await notifier.withdraw(dealtWith.contains);
    } catch (e) {
      debugPrint('[myemail] could not tidy notifications: $e');
    }
  }
}

/// Whether meeting mail whose calendar part is [invite] may have changed
/// the calendar it is about: an invitation, a change to one or a
/// cancellation. Not someone's answer, which changes only who has said yes,
/// nor a new time proposed or turned down, which changes nothing until the
/// organiser moves the meeting. A part that could not be read may be any
/// of them, and counts.
bool mayChangeCalendar(CalendarInvite? invite) =>
    invite == null ||
    !(invite.isReply || invite.isCounter || invite.isDeclineCounter);

/// What Settings, Calendar says of replies to your meetings, read from
/// where the app keeps it, for a pass in an isolate of its own. Off where
/// it cannot be read.
ReplyFiling replyFilingIn(UiStateStore uiState) {
  try {
    return (CalendarPrefs.tryParse(
              uiState.readString(UiStateKeys.calendarPrefs) ?? '',
            ) ??
            const CalendarPrefs())
        .replyFiling;
  } catch (e) {
    debugPrint('[myemail] could not read how replies are filed: $e');
    return ReplyFiling.off;
  }
}

/// [MailEngine.wakeSnoozed], answering the ids of the messages brought
/// back where the engine can say them ([SaysWhatWoke]). Never throws.
Future<List<String>> wakeSnoozedMail(MailEngine engine) async {
  if (engine case final SaysWhatWoke says) return says.wakeSnoozedMail();
  await engine.wakeSnoozed();
  return const [];
}

/// What one pass did, for the logs and for the tests.
class BackgroundSyncReport {
  const BackgroundSyncReport({
    this.posted = 0,
    this.foldersScanned = 0,
    this.failures = const [],
    this.accounts = 0,
    this.unreachable = 0,
    this.synced = const {},
    this.meetingMail = const {},
  });

  final int posted;
  final int foldersScanned;
  final List<String> failures;

  /// How many accounts the pass tried, and how many of those it could not
  /// reach at all.
  final int accounts;
  final int unreachable;

  /// The folders the pass synced, whose mail is now in the cache: see
  /// `MailboxWidgets.refresh`.
  final Set<String> synced;

  /// The accounts the pass found new meeting mail in that may have changed
  /// their calendars (see [mayChangeCalendar]): an invitation, a change or
  /// a cancellation, by what was read to announce it, and any not
  /// announced, which is not opened to see. Each is read again in the same
  /// pass, so the reminders, the widget and the morning agenda have the
  /// new times: see `keepCalendarAfterPass` (calendar idea #74).
  final Set<String> meetingMail;

  bool get ok => failures.isEmpty;

  /// Whether trying again soon could go better: every account failed, and
  /// at least one only for want of a connection.
  ///
  /// Not merely "something failed". WorkManager answers a failed pass with
  /// an exponential backoff, and one account whose sign-in had lapsed
  /// failed every pass, so "Occasionally" soon ran every five hours for
  /// the healthy accounts too. Retrying cannot fix a sign-in.
  bool get worthRetrying =>
      accounts > 0 && failures.length >= accounts && unreachable > 0;

  @override
  String toString() => 'BackgroundSyncReport(posted: $posted, '
      'folders: $foldersScanned, failures: ${failures.length})';
}

import 'dart:convert';
import 'dart:math' show Random;

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter/foundation.dart' show debugPrint, immutable;
import 'package:http/http.dart' as http;

import '../../domain/duet_settings.dart';
import '../../domain/folder_role.dart';
import '../../domain/mail_message.dart';
import '../credential_store.dart';
import '../mail_engine.dart';
import '../ui_state_store.dart';

/// What one pass did, for Settings, Claude (Duet) to say.
typedef DuetResult = ({bool ran, int sent, String line});

/// What [DuetUploader.clearWaiting] did: how many accounts were [waiting]
/// to be cleared from the connector, and what went wrong, in a sentence:
/// null where each was cleared.
typedef DuetClearResult = ({int waiting, String? problem});

/// What the connector last took of an account from this device: a digest
/// of the upload, and when. See `DuetUploader._digestOf`.
typedef _Posted = ({String digest, DateTime at});

/// How the connector answered a request: [problem] null where it took it,
/// else what went wrong, in a sentence; [answered] false where no answer
/// came, so an upload may still be on its way to it; [gaveWay] where it gave
/// an upload way to a clear that came while it had it, keeping none of it;
/// [status] its HTTP status, null where none came.
typedef _Answer = ({
  String? problem,
  bool answered,
  bool gaveWay,
  int? status,
});

/// What is wrong with sending to the connector, for Settings and the Duet
/// screen: the upload key [refused] (a 401 or 403, to an upload or to
/// Duet's meetings), or else the connector failing [since] then, with an
/// error whose HTTP [status] it is, or with no answer at all (null).
@immutable
class DuetTrouble {
  const DuetTrouble({required this.refused, required this.since, this.status});

  final bool refused;
  final DateTime since;
  final int? status;
}

/// What the connector said to one pass's requests, all told.
class _Heard {
  /// One answered with a 200.
  bool taken = false;

  /// One answered with a 401 or 403: the upload key refused.
  bool refused = false;

  /// One that failed otherwise, and the HTTP status of the last such, null
  /// where it had no answer.
  bool failed = false;
  int? status;

  void add(_Answer answer) {
    switch (answer.status) {
      case 200:
        taken = true;
      case 401 || 403:
        refused = true;
      case final status:
        failed = true;
        this.status = status;
    }
  }
}

/// MyEmail's half of the connector for Claude (C:/dev/myemail-duet): the
/// newest Inbox messages of the accounts ticked in Settings, Claude (Duet),
/// sent as text after a mail check, with no attachments. With each keep
/// account's goes the list of what its Inbox holds now, so what leaves it
/// leaves the connector too. A read-once account (Hadco) sends only the last
/// day's mail, which the connector deletes once Duet has read it.
///
/// Each message is sent once: the ids sent are kept on the phone, by
/// account, which is also the record of the accounts on the connector. An
/// account goes on it before its first upload, whatever the answer: kept
/// but answered otherwise, it is on the connector all the same. One
/// unticked, removed, or every one with the switch off, is cleared from it.
///
/// An account with nothing new, its name, its policy, its Inbox and the
/// connector's address as they were when the connector last took it, is not
/// sent again until [resendAfter] (a read-once account's until
/// [readOnceResendAfter]): each upload rewrites the account's file in the
/// connector's Blob store, whose operations are counted by the month.
class DuetUploader {
  DuetUploader({
    required this.engine,
    required this.ui,
    required this.secrets,
    http.Client? client,
    DateTime Function()? clock,
  })  : _given = client,
        _clock = clock ?? DateTime.now;

  final MailEngine engine;
  final UiStateStore ui;
  final CredentialStore secrets;
  final http.Client? _given;
  final DateTime Function() _clock;

  /// Where the upload key is kept, beside the account secrets.
  static const keyName = 'duet-upload-key';

  /// The newest messages of an Inbox looked at for new ones.
  static const newest = 30;

  /// At most this many messages' text fetched per account in one pass.
  static const perPass = 20;

  /// The Inbox's newest ids sent as what it holds.
  static const keepIds = 200;

  /// The ids sent remembered per account.
  static const remembered = 500;

  static const readOnceWindow = Duration(days: 1);
  static const textChars = 20000;

  /// How long a keep account with nothing new goes unsent at most: then it
  /// is sent all the same, so what another device or an upload gone astray
  /// left on the connector is put right within that time. The mail itself
  /// goes once: a store emptied by hand still needs Send everything again.
  static const resendAfter = Duration(hours: 3);

  /// The same for a read-once account (Hadco's), which went every pass,
  /// some 288 times a day. Its upload carries no list of what its Inbox
  /// holds, so what leaves the Inbox stays on the connector until Duet has
  /// read it or its day is up, sent or not; and the connector takes out
  /// what is past its day as Duet lists, searches or reads, not only as an
  /// upload comes. Skipped, then, it leaves nothing there for longer.
  static const readOnceResendAfter = Duration(hours: 1);

  /// The longest a routine pass waits after passes that failed: the wait
  /// doubles from [run]'s `every` at each failure in a row, up to this.
  static const longestWait = Duration(hours: 1);

  /// What a pass, or a clear, says where the phone's secure storage would
  /// not give the upload key.
  static const keyNotRead = 'The upload key could not be read.';

  /// What a pass, or a clear, says where something unforeseen stopped it:
  /// never the error's own text (see [run]).
  static const somethingWrong = 'Something went wrong in MyEmail.';

  /// Bring the connector up to date, if switched on and [every] has passed
  /// since the last time (or [force]). Never throws: what went wrong is the
  /// answer's line, and kept for the settings screen.
  ///
  /// The connector reads the key only once a whole upload has arrived, so
  /// a pass with a key it refuses, or while it fails, sends the whole batch
  /// for nothing. A key it refused is not used again by a routine pass
  /// until it is changed, or Send now ([force]) gets through with it; and
  /// after passes that failed otherwise, a routine pass waits twice as
  /// long each time, up to [longestWait], until one gets through.
  Future<DuetResult> run({
    bool force = false,
    Duration every = const Duration(minutes: 5),
  }) async {
    // As the device has them: the worker's copy was read as its pass
    // began, after a mail check that can take minutes, and could still have
    // an account Ron had unticked since. Read again as each account goes.
    final settings = await _readSettings();
    // What was sent and when, as the device has it. The worker sends too,
    // through its own copy of the settings, and the app's copy, kept for
    // hours by push, did not have it: the app sent the same mail again.
    final sentIds = await _readSent();
    // Switched off, a pass only clears what was sent. It used to do nothing
    // at all, and the mail stayed on the connector for Duet to read.
    if (!settings.enabled && sentIds.isEmpty) {
      return (ran: false, sent: 0, line: '');
    }
    final now = _clock();
    final last =
        DateTime.tryParse(await _readNow(UiStateKeys.duetLastRun) ?? '');
    final wait =
        force ? every : await _waitAfterFailures(every, settings.server);
    if (!force && last != null && now.difference(last) < wait && !now.isBefore(last)) {
      return (ran: false, sent: 0, line: '');
    }
    final String key;
    try {
      key = (await secrets.readSecret(keyName))?.trim() ?? '';
    } catch (e) {
      // The phone's secure storage failing: said, not thrown. Thrown, Send
      // now spun for ever, and the Duet screen said nothing.
      debugPrint('[myemail] duet: key not read: ${e.runtimeType}');
      await ui.writeString(UiStateKeys.duetLastRun, now.toIso8601String());
      await _keepStatus(now, keyNotRead, ok: false);
      return (ran: true, sent: 0, line: keyNotRead);
    }
    // With no key nothing is sent, nor cleared: the Duet screen's Remove
    // key clears what is waiting before it takes the key away
    // ([clearWaiting]).
    if (key.isEmpty) return (ran: false, sent: 0, line: '');
    if (!force && await keyRefused(ui, key, server: settings.server)) {
      return (ran: false, sent: 0, line: '');
    }
    await ui.writeString(UiStateKeys.duetLastRun, now.toIso8601String());
    // Read as what was sent is, and for the same reason: the worker's
    // posts are the connector's as much as the app's.
    final posted = await _readPosted();
    // Each account's upload stamp as this pass found it, before any clear
    // goes: see [_keepSent].
    final stamps = await _readStamps();
    // This pass's word on each account it sends: what the connector took,
    // or not known. Put with what the device has at the end: see
    // [_keepPosted].
    final changed = <String, _Posted>{};
    // The accounts this pass cleared from the connector, and those it sent
    // to, whatever the answer: put with the record at the end.
    final cleared = <String>{};
    final sentTo = <String>{};
    final heard = _Heard();

    final client = _given ?? http.Client();
    var sent = 0;
    final problems = <String>[];
    try {
      final accounts = await engine.loadAccounts();
      final onIt = _onIt(settings, {for (final a in accounts) a.id});
      await _clear(
        client,
        settings,
        key,
        [for (final id in sentIds.keys) if (!onIt.contains(id)) id],
        stamps,
        cleared,
        problems,
        heard,
      );
      for (final account in accounts) {
        if (!onIt.contains(account.id)) continue;
        final readOnce = settings.readOnce.contains(account.id);
        final folders = await engine.cachedFolders(account.id);
        final inbox =
            folders.where((f) => f.role == FolderRole.inbox).firstOrNull;
        if (inbox == null) continue;
        final list = [
          ...await engine.cachedMessages(inbox.id, limit: keepIds),
        ]..sort((a, b) => b.date.compareTo(a.date));
        final already = {...?sentIds[account.id]};
        final fresh = [
          for (final m in list.take(newest))
            if (!already.contains(m.id) &&
                (!readOnce || now.difference(m.date) < readOnceWindow))
              m,
        ].take(perPass);
        final messages = <Map<String, Object?>>[];
        for (final m in fresh) {
          String text;
          try {
            text = (await engine.loadMessageBody(m.id)).text;
          } catch (e) {
            // Its text another time; the others go now. Logged by the
            // error's kind alone: its text, or the message's id, could
            // carry what the mail says or who it is from.
            debugPrint('[myemail] duet: a text not read: ${e.runtimeType}');
            continue;
          }
          messages.add(_messageJson(m, text));
        }
        final about = {
          'key': account.id,
          'name': account.displayName,
          'policy': readOnce ? 'readOnce' : 'keep',
        };
        final holds = [for (final m in list) m.id];
        final keep = readOnce ? null : holds;
        // What the Inbox holds is in a read-once account's digest too, though
        // not in its upload: anything gone from the Inbox, like anything
        // new, sends it at the next pass.
        final digest = await _digestOf(settings, about, holds);
        // Nothing it would change: the connector writes the same file
        // again. A read-once account's went every pass, as its upload was
        // taken to be when the connector takes out what is past its day:
        // it is not the only time (see [readOnceResendAfter]).
        if (!force &&
            messages.isEmpty &&
            _unchanged(
              posted[account.id],
              digest,
              now,
              within: readOnce ? readOnceResendAfter : resendAfter,
            )) {
          continue;
        }
        // Unticked, or switched off, since the pass began: not sent. What
        // was sent of it before is cleared at the next pass.
        final current = await _readSettings();
        if (!_sends(current, account.id)) continue;
        // The connector's address changed since the pass began: the old
        // one has been cleared, and the record is the new one's. Sent to
        // the old one now, it would stay there.
        if (current.server != settings.server) continue;
        // On the record before it goes, with nothing counted sent: the
        // connector keeps an upload before it answers, so one answered
        // otherwise, or not at all, or a pass stopped on its way, may have
        // left it there, and only an account on the record is cleared.
        final mine = await _noteGoing(account.id);
        sentTo.add(account.id);
        final answer = await _post(client, settings, key, {
          'account': about,
          'messages': messages,
          'keep': ?keep,
        });
        // The address changed while it went, the old connector cleared
        // just before: what it left there is not on the new one, whose
        // record this is now. Counted, it was never sent there. Nothing
        // of it counts, nor what the old one said, and the next pass sends
        // it all to the new one.
        if ((await _readSettings()).server != settings.server) {
          changed[account.id] = (digest: '', at: now);
          await _noteAnswered(account.id, mine, answered: answer.answered);
          continue;
        }
        heard.add(answer);
        if (answer.problem != null || answer.gaveWay) {
          if (answer.problem case final problem?) problems.add(problem);
          // Kept before the answer was lost, or not at all, or given way
          // to a clear: not known, so not assumed. A digest no upload has,
          // so it never stands for one, and another pass sees that this
          // one sent it.
          changed[account.id] = (digest: '', at: now);
          // On the record again all the same: a pass that cleared it
          // meanwhile may have taken it off before this reached the
          // connector.
          await _noteAnswered(account.id, mine, answered: answer.answered);
          continue;
        }
        changed[account.id] = (digest: digest, at: now);
        sent += messages.length;
        // Kept at once, not only at the end: a pass stopped after this would
        // send the same mail again.
        await _noteAnswered(
          account.id,
          mine,
          ids: [for (final m in messages) '${m['id']}'],
        );
      }
    } catch (e) {
      // A sentence of the app's own for the status line, and the error's
      // kind alone for the log: its text, which went to both, can carry an
      // address, a folder's name or what a server said.
      debugPrint('[myemail] duet: pass stopped: ${e.runtimeType}');
      problems.add(somethingWrong);
    } finally {
      if (_given == null) client.close();
    }
    final kept = await _keepSent(stamps, cleared, sentTo);
    await _keepPosted(posted, changed, kept);
    await _keepHeard(heard, key, settings.server, now);
    // A pass that left every account alone says Up to date, which it is.
    final line = switch (sent) {
      _ when problems.isNotEmpty => problems.first,
      _ when !settings.enabled => 'Cleared from your connector',
      0 => 'Up to date',
      1 => 'Sent 1 message',
      _ => 'Sent $sent messages',
    };
    await _keepStatus(now, line, ok: problems.isEmpty);
    return (ran: true, sent: sent, line: line);
  }

  /// The clears waiting, and only those: the accounts on the record of
  /// what is on the connector that are no longer sent (unticked, removed,
  /// or every one, switched off), cleared from it now, while the key still
  /// works. For Remove key on the Duet screen, before the key goes: a
  /// clear left for the next pass would then have no key, and what was
  /// sent would stay on the connector. Nothing is uploaded. Never throws.
  Future<DuetClearResult> clearWaiting() => _clearOnly(everyAccount: false);

  /// Before the connector's address is changed (the Duet screen): every
  /// account on the record of what is on the connector cleared from it, at
  /// the address set now and with the key kept, while they still reach
  /// it, as Remove key clears before the key goes. Once the address is
  /// changed only the new connector is asked, and the old one would keep
  /// what it has for good. Nothing is uploaded; [forgetConnector] follows.
  /// Never throws.
  Future<DuetClearResult> clearConnector() => _clearOnly(everyAccount: true);

  /// [clearWaiting], or where [everyAccount], [clearConnector].
  Future<DuetClearResult> _clearOnly({required bool everyAccount}) async {
    final now = _clock();
    var waiting = 0;
    final client = _given ?? http.Client();
    try {
      final settings = await _readSettings();
      final sentIds = await _readSent();
      final accounts = await engine.loadAccounts();
      final onIt = _onIt(settings, {for (final a in accounts) a.id});
      bool clears(String id) => everyAccount || !onIt.contains(id);
      final gone = [
        for (final id in sentIds.keys)
          if (clears(id)) id,
      ];
      waiting = gone.length;
      if (gone.isEmpty) return (waiting: 0, problem: null);
      final String key;
      try {
        key = (await secrets.readSecret(keyName))?.trim() ?? '';
      } catch (e) {
        debugPrint('[myemail] duet: key not read: ${e.runtimeType}');
        return (waiting: waiting, problem: keyNotRead);
      }
      if (key.isEmpty) {
        return (waiting: waiting, problem: 'There is no upload key.');
      }
      final posted = await _readPosted();
      final stamps = await _readStamps();
      final cleared = <String>{};
      final problems = <String>[];
      final heard = _Heard();
      await _clear(
          client, settings, key, gone, stamps, cleared, problems, heard);
      await _keepHeard(heard, key, settings.server, now);
      final kept = await _keepSent(stamps, cleared, const {});
      await _keepPosted(posted, const {}, kept);
      // Cleared, but kept on the record all the same: an upload of it that
      // may still reach the connector (see [_keepSent]).
      final problem = problems.firstOrNull ??
          (kept.keys.any(clears)
              ? 'Something sent a moment ago may still reach your connector.'
              : null);
      // Before an address is changed, what went wrong is asked about, and
      // the status line would say it of the new connector once changed.
      if (!everyAccount || problem == null) {
        await _keepStatus(
          now,
          problem ??
              (everyAccount
                  ? 'Cleared from your old connector'
                  : 'Cleared from your connector'),
          ok: problem == null,
        );
      }
      return (waiting: waiting, problem: problem);
    } catch (e) {
      debugPrint('[myemail] duet: clears not done: ${e.runtimeType}');
      return (waiting: waiting, problem: somethingWrong);
    } finally {
      if (_given == null) client.close();
    }
  }

  /// [key], typed on the Duet screen, kept as the upload key, and what the
  /// connector last took forgotten, so the next pass sends every account
  /// with it, not hours later. The key itself is kept only with the
  /// account secrets.
  Future<void> keepKey(String key) async {
    await secrets.writeSecret(keyName, key);
    await forgetPosted();
    // Another key than the one refused: tried at the next pass.
    final refused = await _readRecord(ui, UiStateKeys.duetRefusedKey);
    final server = (await _readSettings()).server;
    if (refused != null && refused['key'] != await keyMark(key, server)) {
      await ui.writeString(UiStateKeys.duetRefusedKey, null);
    }
  }

  /// [key] as the connector reads it: its letters and digits, in capitals.
  /// Typed on the phone, so its dashes, spaces and case do not count.
  static String typedKey(String key) =>
      key.replaceAll(RegExp('[^A-Za-z0-9]'), '').toUpperCase();

  /// The upload key taken away: for Remove key, once [clearWaiting] is
  /// done, or Ron would have it go all the same. With no key nothing is
  /// sent, so what was wrong with sending is forgotten too.
  Future<void> removeKey() async {
    await secrets.deleteSecret(keyName);
    await ui.writeString(UiStateKeys.duetRefusedKey, null);
    await ui.writeString(UiStateKeys.duetFailing, null);
  }

  /// A short hash of [key] at the connector at [server], to know it by
  /// without keeping it: the first 16 hex digits of the SHA-256 of the
  /// address and the key as the connector reads it ([typedKey]). Another
  /// address is another connector, which may take the key.
  static Future<String> keyMark(String key, String server) async {
    final hash = await Sha256()
        .hash(utf8.encode('${_connectorAt(server)}\n${typedKey(key)}'));
    return [
      for (final b in hash.bytes.take(8)) b.toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  /// [server] as one connector's address, however it is written.
  static String _connectorAt(String server) =>
      server.trim().replaceAll(RegExp(r'/+$'), '');

  /// The record of the connector failing, where it is of the one at
  /// [server]: another address is another connector, whose checks need not
  /// wait. One that does not say (none written before it did) is taken as
  /// of [server].
  static Future<Map<Object?, Object?>?> _failingAt(
    UiStateStore ui,
    String server,
  ) async {
    final failing = await _readRecord(ui, UiStateKeys.duetFailing);
    final at = failing?['server'];
    return at is String && at != _connectorAt(server) ? null : failing;
  }

  /// The connector's address as Settings, Claude (Duet) has it now.
  static Future<String> _serverNow(UiStateStore ui) async {
    String? text;
    try {
      text = await ui.readFresh(UiStateKeys.duet);
    } catch (_) {
      text = ui.readString(UiStateKeys.duet);
    }
    return DuetSettings.fromJson(text).server;
  }

  /// Whether [key] is the one the connector at [server] (the address set
  /// now, where not given) last refused: a routine pass, of uploads or of
  /// Duet's meetings, does not use it. Never throws.
  static Future<bool> keyRefused(
    UiStateStore ui,
    String key, {
    String? server,
  }) async {
    try {
      final refused = await _readRecord(ui, UiStateKeys.duetRefusedKey);
      if (refused == null) return false;
      return refused['key'] ==
          await keyMark(key, server ?? await _serverNow(ui));
    } catch (e) {
      debugPrint('[myemail] duet: refused key not read: ${e.runtimeType}');
      return false;
    }
  }

  /// [key] refused by the connector at [server] (the address set now,
  /// where not given), as of [now]: kept by its hash ([keyMark]), and since
  /// when, unless it is kept already. Never throws.
  static Future<void> noteRefused(
    UiStateStore ui,
    String key,
    DateTime now, {
    String? server,
  }) async {
    try {
      final mark = await keyMark(key, server ?? await _serverNow(ui));
      final refused = await _readRecord(ui, UiStateKeys.duetRefusedKey);
      if (refused != null && refused['key'] == mark) return;
      await ui.writeString(
        UiStateKeys.duetRefusedKey,
        jsonEncode({'key': mark, 'at': now.toIso8601String()}),
      );
    } catch (e) {
      debugPrint('[myemail] duet: refused key not kept: ${e.runtimeType}');
    }
  }

  /// The connector took a request with the key: it is refused no more.
  /// Never throws.
  static Future<void> noteKeyTaken(UiStateStore ui) async {
    try {
      if (await _readRecord(ui, UiStateKeys.duetRefusedKey) == null) return;
      await ui.writeString(UiStateKeys.duetRefusedKey, null);
    } catch (e) {
      debugPrint('[myemail] duet: refused key not forgotten: '
          '${e.runtimeType}');
    }
  }

  /// What is wrong with sending to the connector, as the device has it:
  /// the key kept in [secrets] refused by the connector at the address set
  /// now, or else the connector failing; null for nothing. Never throws.
  static Future<DuetTrouble?> trouble(
    UiStateStore ui,
    CredentialStore secrets,
  ) async {
    try {
      String? key;
      try {
        key = (await secrets.readSecret(keyName))?.trim();
      } catch (e) {
        debugPrint('[myemail] duet: key not read: ${e.runtimeType}');
      }
      final refused = await _readRecord(ui, UiStateKeys.duetRefusedKey);
      if (refused != null &&
          key != null &&
          key.isNotEmpty &&
          await keyRefused(ui, key)) {
        return DuetTrouble(
          refused: true,
          since: DateTime.tryParse('${refused['at']}') ?? DateTime.now(),
        );
      }
      final failing = await _failingAt(ui, await _serverNow(ui));
      final since = DateTime.tryParse('${failing?['since']}');
      if (failing == null || since == null) return null;
      final status = failing['status'];
      return DuetTrouble(
        refused: false,
        since: since,
        status: status is int ? status : null,
      );
    } catch (e) {
      debugPrint('[myemail] duet: trouble not read: ${e.runtimeType}');
      return null;
    }
  }

  /// The accounts on the record of what is on the connector, as the device
  /// has it: one no longer sent is a clear still waiting. Never throws.
  static Future<Set<String>> accountsOnRecord(UiStateStore ui) async {
    try {
      final sent = await _readRecord(ui, UiStateKeys.duetSent);
      return {for (final id in sent?.keys ?? const <Object?>[]) '$id'};
    } catch (e) {
      debugPrint('[myemail] duet: record not read: ${e.runtimeType}');
      return {};
    }
  }

  /// What [heard] says of the key and the connector, kept: a key refused
  /// noted; a pass that failed otherwise counted, for the wait after it
  /// ([_waitAfterFailures]); one that got through with no failure clears
  /// both. A pass that asked nothing changes nothing.
  Future<void> _keepHeard(
    _Heard heard,
    String key,
    String server,
    DateTime now,
  ) async {
    if (heard.refused) {
      await noteRefused(ui, key, now, server: server);
      return;
    }
    if (heard.failed) {
      // Counted again from none at another address.
      final failing = await _failingAt(ui, server);
      final failures = failing?['failures'];
      await ui.writeString(
        UiStateKeys.duetFailing,
        jsonEncode({
          'since': DateTime.tryParse('${failing?['since']}') == null
              ? now.toIso8601String()
              : failing!['since'],
          'failures': (failures is int ? failures : 0) + 1,
          'status': ?heard.status,
          'server': _connectorAt(server),
        }),
      );
      return;
    }
    if (!heard.taken) return;
    await noteKeyTaken(ui);
    if (await _readRecord(ui, UiStateKeys.duetFailing) != null) {
      await ui.writeString(UiStateKeys.duetFailing, null);
    }
  }

  /// How long a routine pass to the connector at [server] waits since the
  /// last: [every], doubled at each pass in a row that failed there, up to
  /// [longestWait]. Its address put right, a check need not wait.
  Future<Duration> _waitAfterFailures(Duration every, String server) async {
    final failing = await _failingAt(ui, server);
    final failures = failing?['failures'];
    if (failures is! int || failures < 1) return every;
    var wait = every;
    for (var i = 0; i < failures && wait < longestWait; i++) {
      wait *= 2;
    }
    return wait > longestWait ? longestWait : wait;
  }

  /// A record of [key] kept as JSON, as the device has it; null for none.
  static Future<Map<Object?, Object?>?> _readRecord(
    UiStateStore ui,
    String key,
  ) async {
    String? text;
    try {
      text = await ui.readFresh(key);
    } catch (_) {
      text = ui.readString(key);
    }
    if (text == null) return null;
    try {
      final j = jsonDecode(text);
      return j is Map ? j : null;
    } on FormatException {
      return null;
    }
  }

  /// The accounts on the connector, while switched on: those ticked that
  /// are still [here]. Any other sent comes off it, whether unticked,
  /// removed (its id stayed ticked, out of sight), or switched off. No
  /// accounts at all is the list not read yet, not every one removed.
  static Set<String> _onIt(DuetSettings settings, Set<String> here) => {
        if (settings.enabled)
          for (final id in settings.accounts)
            if (here.isEmpty || here.contains(id)) id,
      };

  /// Each of [ids] cleared from the connector: those it took added to
  /// [cleared], and what went wrong with the others to [problems].
  Future<void> _clear(
    http.Client client,
    DuetSettings settings,
    String key,
    List<String> ids,
    Map<String, String> stamps,
    Set<String> cleared,
    List<String> problems,
    _Heard heard,
  ) async {
    for (final id in ids) {
      // Nothing of it counted sent from here on, kept so if the pass is
      // stopped after the clear: ticked again, its mail was never sent.
      final left = await _uncount(id);
      stamps[id] = left;
      final answer = await _post(client, settings, key, {
        'account': {'key': id},
        'clear': true,
      });
      heard.add(answer);
      if (answer.problem case final problem?) {
        problems.add(problem);
      } else {
        cleared.add(id);
        await _afterClear(id, left);
      }
    }
  }

  /// How the last pass went, for the Duet screen.
  Future<void> _keepStatus(DateTime at, String line, {required bool ok}) =>
      ui.writeString(
        UiStateKeys.duetStatus,
        jsonEncode({'at': at.toIso8601String(), 'line': line, 'ok': ok}),
      );

  /// Forget what was sent, so the next pass sends the newest again: for a
  /// connector that lost its store, or a fresh start. Which accounts were
  /// sent is kept: it is the only record of what is on the connector, and
  /// one unticked just before would otherwise never be cleared from it.
  Future<void> forgetSent() async {
    final sent = await _readSent();
    await ui.writeString(
      UiStateKeys.duetSent,
      jsonEncode({for (final id in sent.keys) id: const <String>[]}),
    );
    // Nor is what the connector last took known any more.
    await forgetPosted();
  }

  /// Forget what the connector last took, so the next pass sends every
  /// account: for a new upload key, which would otherwise wait up to
  /// [resendAfter] to be used for an account with nothing new.
  Future<void> forgetPosted() => ui.writeString(UiStateKeys.duetPosted, null);

  /// Once the connector's address has changed: the record of what is on
  /// the connector made the new one's, which holds nothing from this
  /// device, so the next pass sends every account there, with its newest
  /// mail; what the connector last took, and the upload stamps, forgotten
  /// with it. What [clearConnector] could not clear stays on the old one.
  Future<void> forgetConnector() async {
    await ui.writeString(UiStateKeys.duetSent, null);
    await ui.writeString(UiStateKeys.duetUploads, null);
    await forgetPosted();
  }

  /// What the connector last took from this device, by account: a digest of
  /// what the upload would leave there besides new mail (see [_digestOf]),
  /// and when. Read fresh, as [_readSent] is.
  Future<Map<String, _Posted>> _readPosted() async {
    try {
      final j = jsonDecode(await _readNow(UiStateKeys.duetPosted) ?? '{}');
      if (j is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in j.entries)
          if (key is String && value is Map && value['digest'] is String)
            if (DateTime.tryParse('${value['at']}') case final at?)
              key: (digest: value['digest'] as String, at: at),
      };
    } on FormatException {
      return {};
    }
  }

  /// What an upload leaves on the connector besides new mail: where it
  /// goes, the account's name and policy, and the ids its Inbox [holds],
  /// sorted, since the connector takes a keep account's as a set. A keep
  /// account's digest is as it was before a read-once account's had them.
  static Future<String> _digestOf(
    DuetSettings settings,
    Map<String, Object?> about,
    List<String> holds,
  ) async {
    final hash = await Sha256().hash(utf8.encode(jsonEncode({
      'server': settings.server,
      'account': about,
      'keep': [...holds]..sort(),
    })));
    return base64Encode(hash.bytes);
  }

  /// Whether [last], what the connector last took of an account, is
  /// [digest] and recent enough to stand for it [now]: taken less than
  /// [within] ago. One from a time ahead of now (the clock put back) does
  /// not.
  static bool _unchanged(
    _Posted? last,
    String digest,
    DateTime now, {
    required Duration within,
  }) =>
      last != null &&
      last.digest == digest &&
      !now.isBefore(last.at) &&
      now.difference(last.at) < within;

  /// [changed], this pass's word on the accounts it sent, put with what the
  /// device has now. The app and the worker pass each with its own copy,
  /// and can pass at once (Send now over a worker's pass): written back
  /// whole, the last to finish won, and a record could describe an upload
  /// the connector had not taken last. So only the accounts this pass sent
  /// are written; the rest stay as the device has them. One whose record
  /// another pass changed since [read] was read is left with none: which
  /// upload the connector took last is not known, so the next pass sends
  /// it, as every pass used to.
  Future<void> _keepPosted(
    Map<String, _Posted> read,
    Map<String, _Posted> changed,
    Map<String, List<String>> sentIds,
  ) async {
    final kept = await _readPosted();
    for (final MapEntry(:key, :value) in changed.entries) {
      if (kept[key] != read[key]) {
        kept.remove(key);
      } else {
        kept[key] = value;
      }
    }
    // An account cleared from the connector is not on it to be left alone.
    kept.removeWhere((id, _) => !sentIds.containsKey(id));
    await ui.writeString(UiStateKeys.duetPosted, jsonEncode({
      for (final MapEntry(:key, :value) in kept.entries)
        key: {'digest': value.digest, 'at': value.at.toIso8601String()},
    }));
  }

  /// As an upload of [id] goes: the account on the record of what is on the
  /// connector, put with the record as the device has it now (the worker
  /// and the app each keep it, and one written whole from what was read at
  /// the start of a pass would take out what the other wrote meanwhile),
  /// and a new upload stamp for it, pending until the upload is answered:
  /// see [_keepSent]. The stamp, for [_noteAnswered].
  Future<String> _noteGoing(String id) async {
    final mine = _stamp(_clock(), pending: true);
    final stamps = await _readStamps();
    stamps[id] = mine;
    await ui.writeString(UiStateKeys.duetUploads, jsonEncode(stamps));
    final kept = await _readSent();
    if (!kept.containsKey(id)) {
      kept[id] = [];
      await ui.writeString(UiStateKeys.duetSent, jsonEncode(kept));
    }
    return mine;
  }

  /// Once the upload of [id] that [_noteGoing] stamped [mine] is answered,
  /// or no answer came ([answered] false): [ids] counted sent, and a new
  /// stamp, which a pass that cleared the account meanwhile sees.
  ///
  /// [ids] count only if the stamp is still [mine]. A clear that came since
  /// this upload went may have taken them: the pass that sent it renews the
  /// stamp before the clear goes ([_uncount]) and as it ends ([_keepSent]).
  /// One taken off the record meanwhile goes back on, with nothing counted.
  /// With no answer the upload may yet reach the connector, so its stamp
  /// stays pending; answered, it is pending no more, unless another upload
  /// of the account is on its way.
  Future<void> _noteAnswered(
    String id,
    String mine, {
    List<String> ids = const [],
    bool answered = true,
  }) async {
    final stamps = await _readStamps();
    final latest = stamps[id];
    final counted = latest == mine ? ids : const <String>[];
    final another = latest != null &&
        _pending(latest) &&
        _uploadOf(latest) != _uploadOf(mine);
    final now = _clock();
    stamps[id] = !answered
        ? _renewed(mine, now)
        : another
            ? _renewed(latest, now)
            : _stamp(now, pending: false);
    await ui.writeString(UiStateKeys.duetUploads, jsonEncode(stamps));
    final kept = await _readSent();
    final was = kept[id];
    // Kept as it is where nothing would change: a write each time the
    // device's store is written to.
    if (was != null && counted.every(was.contains)) return;
    kept[id] =
        was == null ? [] : {...counted, ...was}.take(remembered).toList();
    await ui.writeString(UiStateKeys.duetSent, jsonEncode(kept));
  }

  /// Before [id] is cleared: nothing of it counted sent, and the account on
  /// the record until the pass ends ([_keepSent]); its stamp renewed, so an
  /// upload answered after this counts nothing. The stamp, as this pass
  /// leaves it.
  Future<String> _uncount(String id) async {
    final stamps = await _readStamps();
    final stamp = _renewed(stamps[id], _clock());
    stamps[id] = stamp;
    await ui.writeString(UiStateKeys.duetUploads, jsonEncode(stamps));
    final kept = await _readSent();
    if (kept[id]?.isEmpty != true) {
      kept[id] = [];
      await ui.writeString(UiStateKeys.duetSent, jsonEncode(kept));
    }
    return stamp;
  }

  /// Once [id]'s clear is answered: an upload of it noted since [_uncount]
  /// left its stamp [left] may have reached the connector before the clear
  /// did, its mail counted sent though the clear took it, so nothing of it
  /// counts, at once, not only as the pass ends: a pass stopped before then
  /// left it counted, never to be sent again. The pass's own copy of the
  /// stamp stays [left], so [_keepSent] keeps the account on the record and
  /// the next pass clears it again.
  Future<void> _afterClear(String id, String left) async {
    final stamps = await _readStamps();
    if (stamps[id] == left) return;
    stamps[id] = _renewed(stamps[id], _clock());
    await ui.writeString(UiStateKeys.duetUploads, jsonEncode(stamps));
    final kept = await _readSent();
    if (kept[id]?.isEmpty == true) return;
    kept[id] = [];
    await ui.writeString(UiStateKeys.duetSent, jsonEncode(kept));
  }

  /// The record of what is on the connector as this pass leaves it, put
  /// with the record as the device has it now. The app and the worker pass
  /// each with its own copy, and can pass at once (Send now over a worker's
  /// pass): written back whole from what was read at the start, the last to
  /// finish won, and an account the other had sent to after this pass
  /// cleared it came off the record while on the connector, never cleared.
  ///
  /// So each account this pass sent to ([sentTo]) stays on it, whatever the
  /// answer, and one it [cleared] comes off only if its upload stamp is as
  /// this pass left it in [stamps], and not of an upload that may still be
  /// on its way. Each upload renews the stamp as it goes, pending, and once
  /// it is answered (see [_noteGoing]), so one that reached the connector
  /// after the clear has changed it, or is pending: a pass stopped before
  /// the answer came leaves it pending, and the account on the record until
  /// no upload of it can still arrive ([inFlight]). The ids sent would not
  /// do: an upload with no new mail leaves them as they were.
  ///
  /// One kept is kept with nothing counted sent, since the clear took what
  /// was sent before it, and its stamp renewed, so an upload answered after
  /// this counts nothing. One that comes off loses its stamp too.
  Future<Map<String, List<String>>> _keepSent(
    Map<String, String> stamps,
    Set<String> cleared,
    Set<String> sentTo,
  ) async {
    if (cleared.isEmpty && sentTo.isEmpty) return _readSent();
    final now = _clock();
    final latest = await _readStamps();
    final off = {
      for (final id in cleared)
        if (latest[id] == stamps[id] && !_onItsWay(latest[id], now)) id,
    };
    if (cleared.isNotEmpty) {
      for (final id in cleared) {
        if (off.contains(id)) {
          latest.remove(id);
        } else {
          latest[id] = _renewed(latest[id], now);
        }
      }
      await ui.writeString(UiStateKeys.duetUploads, jsonEncode(latest));
    }
    final kept = await _readSent();
    var changes = false;
    for (final id in sentTo) {
      if (kept.containsKey(id)) continue;
      kept[id] = [];
      changes = true;
    }
    for (final id in cleared) {
      if (off.contains(id)) {
        if (kept.remove(id) != null) changes = true;
      } else if (kept[id]?.isEmpty != true) {
        kept[id] = [];
        changes = true;
      }
    }
    if (changes) {
      await ui.writeString(UiStateKeys.duetSent, jsonEncode(kept));
    }
    return kept;
  }

  /// How long an upload may still reach the connector after it went: the
  /// minute this side waits for an answer, and the connector's own limit,
  /// with room to spare. That limit is Vercel's default of 300 seconds, as
  /// the connector sets no maxDuration: raised there, this must go up too.
  static const inFlight = Duration(minutes: 10);

  static final _random = Random();

  static String _token() => _random.nextInt(0xFFFFFFFF).toRadixString(36);

  /// A new upload stamp: when its upload went, which upload, a part new at
  /// each renewal, and `.p` while the upload is pending, not yet answered.
  static String _stamp(
    DateTime went, {
    required bool pending,
    String? upload,
  }) =>
      '${upload ?? '${went.microsecondsSinceEpoch}.${_token()}'}.${_token()}'
      '${pending ? '.p' : ''}';

  /// [stamp] renewed: as new, but for the same upload, gone at the same
  /// time and as pending; a new one as of [now] where there was none.
  static String _renewed(String? stamp, DateTime now) {
    final upload = _uploadOf(stamp);
    final went = _wentAt(stamp);
    return upload == null || went == null
        ? _stamp(now, pending: false)
        : _stamp(went, pending: _pending(stamp), upload: upload);
  }

  /// Which upload [stamp] is of: its time and first token.
  static String? _uploadOf(String? stamp) {
    final parts = stamp?.split('.') ?? const <String>[];
    return parts.length < 3 ? null : '${parts[0]}.${parts[1]}';
  }

  static DateTime? _wentAt(String? stamp) {
    final us = int.tryParse(stamp?.split('.').first ?? '');
    return us == null ? null : DateTime.fromMicrosecondsSinceEpoch(us);
  }

  static bool _pending(String? stamp) => stamp?.endsWith('.p') ?? false;

  /// Whether [stamp]'s upload may still reach the connector [now]: not
  /// answered, and gone less than [inFlight] ago. One from a time ahead of
  /// now (the clock put back) is not.
  static bool _onItsWay(String? stamp, DateTime now) {
    final went = _wentAt(stamp);
    return _pending(stamp) &&
        went != null &&
        !now.isBefore(went) &&
        now.difference(went) < inFlight;
  }

  /// Each account's upload stamp, as the device has it: see [_keepSent].
  Future<Map<String, String>> _readStamps() async {
    try {
      final j = jsonDecode(await _readNow(UiStateKeys.duetUploads) ?? '{}');
      if (j is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in j.entries)
          if (key is String && value is String) key: value,
      };
    } on FormatException {
      return {};
    }
  }

  /// Settings, Claude (Duet), as the device has them now.
  Future<DuetSettings> _readSettings() async =>
      DuetSettings.fromJson(await _readNow(UiStateKeys.duet));

  /// Whether [settings] send [id]'s Inbox: switched on, and it ticked.
  static bool _sends(DuetSettings settings, String id) =>
      settings.enabled && settings.accounts.contains(id);

  Future<Map<String, List<String>>> _readSent() async {
    try {
      final j = jsonDecode(await _readNow(UiStateKeys.duetSent) ?? '{}');
      if (j is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in j.entries)
          if (key is String && value is List) key: [for (final v in value) '$v'],
      };
    } on FormatException {
      return {};
    }
  }

  /// [key] as the device has it now, or as this copy has it where the
  /// device will not say: [run] never throws.
  Future<String?> _readNow(String key) async {
    try {
      return await ui.readFresh(key);
    } catch (e) {
      debugPrint('[myemail] duet: $key read from the copy: ${e.runtimeType}');
      return ui.readString(key);
    }
  }

  static String _address(MailAddress a) =>
      a.name == null || a.name!.trim().isEmpty ? a.email : '${a.name} <${a.email}>';

  static Map<String, Object?> _messageJson(MailMessage m, String text) => {
        'id': m.id,
        'from': _address(m.from),
        'to': [for (final a in m.to) _address(a)].join(', '),
        'date': m.date.toUtc().toIso8601String(),
        'subject': m.subject,
        'text': text.length > textChars ? text.substring(0, textChars) : text,
      };

  /// How the connector answered: see [_Answer].
  Future<_Answer> _post(
    http.Client client,
    DuetSettings settings,
    String key,
    Map<String, Object?> body,
  ) async {
    final base = settings.server.replaceAll(RegExp(r'/+$'), '');
    try {
      final response = await client
          .post(
            Uri.parse('$base/api/upload'),
            headers: {
              'Content-Type': 'application/json',
              'X-MyEmail-Upload-Key': key,
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 60));
      final problem = switch (response.statusCode) {
        200 => null,
        401 || 403 => 'The connector does not take this upload key.',
        _ => 'The connector refused it (HTTP ${response.statusCode}).',
      };
      return (
        problem: problem,
        answered: true,
        gaveWay: problem == null && _gaveWay(response.body),
        status: response.statusCode,
      );
    } catch (e) {
      return (
        problem: 'Could not reach the connector.',
        answered: false,
        gaveWay: false,
        status: null,
      );
    }
  }

  /// Whether [body], the connector's answer to an upload, says it gave way
  /// to a clear that came while it had the upload: it kept none of it.
  static bool _gaveWay(String body) {
    try {
      final j = jsonDecode(body);
      return j is Map && j['clearedMeanwhile'] == true;
    } catch (_) {
      return false;
    }
  }
}

/// [DuetUploader.run] where something should not wait on it or fail with
/// it: the background passes and the app's coming to the front.
Future<void> sendToDuetIfDue(
  MailEngine engine,
  UiStateStore ui,
  CredentialStore secrets,
) async {
  try {
    final result =
        await DuetUploader(engine: engine, ui: ui, secrets: secrets).run();
    // The line is one of the app's own sentences, never an error's text.
    if (result.ran) debugPrint('[myemail] duet: ${result.line}');
  } catch (e) {
    debugPrint('[myemail] duet: ${e.runtimeType}');
  }
}

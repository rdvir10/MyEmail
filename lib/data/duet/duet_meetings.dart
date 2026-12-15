import 'dart:convert';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart' show debugPrint, immutable;
import 'package:http/http.dart' as http;

import '../../domain/calendar_event.dart' show EventShowAs;
import '../../domain/clock_text.dart';
import '../../domain/duet_settings.dart';
import '../../domain/error_report.dart' show NeedsSignIn;
import '../../domain/meeting.dart';
import '../../domain/meeting_alerts.dart' show calendarDayPayload;
import '../../domain/password_expiry.dart' show passwordPayload;
import '../../domain/time_zones.dart';
import '../../domain/account.dart';
import '../calendar/account_calendar.dart';
import '../calendar/calendar_not_taken.dart';
import '../credential_store.dart';
import '../mail_engine.dart';
import '../notifications/mail_notifier.dart';
import '../ui_state_store.dart';
import 'duet_uploader.dart' show DuetUploader;

/// What one pass did: [ran] false where it was off or not due; how many
/// requests it [took], reported [added] (those it added on a pass before
/// too, their report lost) and reported [failed], and how many it [left]
/// for a later pass; whether it [made] a meeting itself; and the account
/// they went to.
typedef DuetMeetingsResult = ({
  bool ran,
  int took,
  int added,
  int failed,
  int left,
  bool made,
  String? accountId,
});

/// One meeting Duet asked for, as the connector hands it out: see
/// C:/dev/myemail-duet, api/meetings.js. Times as the request wrote them,
/// "2026-12-19T10:00", or a day, "2026-12-19", and for a whole day [end]
/// is its last day. A whole day has no zone: it is on the phone's clock.
@immutable
class DuetMeetingRequest {
  const DuetMeetingRequest({
    required this.id,
    required this.title,
    required this.allDay,
    required this.start,
    required this.end,
    this.timeZone,
    this.reminderMinutes,
    this.showAs,
    this.location,
    this.notes,
    this.made,
  });

  /// The connector's id, 32 lowercase hex digits: what the result is
  /// reported under, and the calendar's transaction id, so a second try
  /// gives back the event the first made.
  final String id;
  final String title;
  final bool allDay;
  final String start;
  final String end;

  /// The IANA zone the times are in, or null for the phone's own. Not
  /// read for a whole day.
  final String? timeZone;
  final int? reminderMinutes;
  final String? showAs;
  final String? location;
  final String? notes;

  /// When Duet asked for it, as the connector says; null where it does not
  /// say (one deployed before it did) or says something no time can be.
  final DateTime? made;

  /// Read leniently, so a request with a field gone wrong is still
  /// reported as failed, with why. Null for one with no id, which cannot
  /// be reported at all.
  static DuetMeetingRequest? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;
    String? text(String key) {
      final v = json[key];
      return v is String ? v : null;
    }

    // An empty name is none: the phone's own.
    final zone = text('timeZone')?.trim();
    final reminder = json['reminderMinutes'];
    // Milliseconds since 1970, within the years a DateTime holds.
    final made = json['made'];
    return DuetMeetingRequest(
      id: id,
      title: text('title') ?? '',
      allDay: json['allDay'] == true,
      start: text('start') ?? '',
      end: text('end') ?? '',
      timeZone: zone == null || zone.isEmpty ? null : zone,
      reminderMinutes: reminder is num ? reminder.toInt() : null,
      showAs: text('showAs'),
      location: text('location'),
      notes: text('notes'),
      made: made is num && made.isFinite && made > 0 && made <= 8.64e15
          ? DateTime.fromMillisecondsSinceEpoch(made.toInt(), isUtc: true)
          : null,
    );
  }
}

/// A request that cannot become a meeting, and why, in plain words: the
/// reason reported to the connector, and said to Ron.
class DuetMeetingRefused implements Exception {
  const DuetMeetingRefused(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// A request that cannot be added on this pass but may be on a later one:
/// a whole day while the phone's zone is not known, which the background
/// cannot ask and the app in front can. Not reported, so the connector
/// hands it out again.
class DuetMeetingNotYet implements Exception {
  const DuetMeetingNotYet();

  @override
  String toString() => 'DuetMeetingNotYet';
}

/// The meetings Duet asks for on Ron's calendar (C:/dev/myemail-duet's
/// add_meeting): taken from the connector, put on the calendar of the
/// account Settings, Claude (Duet) names, through the app's own calendar
/// code, and reported back. The sign-in stays on the phone; the connector
/// only keeps the requests.
///
/// Each meeting goes on that account's main calendar with nobody invited
/// and no online link, so nothing is sent to anyone. One that cannot be
/// added for good (refused, or its time gone) is reported failed; one that
/// cannot be added just now (no connection, a server in trouble, a
/// throttle, a sign-in to redo) is not reported at all: the connector hands
/// it out again once this device's ten minutes with it are up, and the
/// request's id, given as the calendar's transaction id, has a second try
/// answered with the event the first made. One held back like that for
/// [giveUpAfter] is reported failed after all, with why. Ron is told of
/// each added, and each failed, and once of each held up for a sign-in to
/// redo.
///
/// What this device added is kept ([keptFor]), so one handed out again
/// after its report was lost is reported again without going near the
/// calendar, and Ron is not told twice.
class DuetMeetings {
  DuetMeetings({
    required this.engine,
    required this.ui,
    required this.secrets,
    required this.notifier,
    http.Client? client,
    DateTime Function()? clock,
  })  : _given = client,
        _clock = clock ?? DateTime.now;

  final MailEngine engine;
  final UiStateStore ui;
  final CredentialStore secrets;
  final MailNotifier notifier;
  final http.Client? _given;
  final DateTime Function() _clock;

  /// How often the connector is asked at most: every ask costs it a read
  /// of its store, and add_meeting says "usually within five minutes".
  static const every = Duration(minutes: 5);

  /// At most this many taken in one pass: as many as the connector hands
  /// out, and all reported in one call.
  static const perTake = 10;

  /// How long after the take the requests taken are worked on: the rest
  /// are left, well before the connector's ten minutes with them are up
  /// and it hands them out again.
  static const handleFor = Duration(minutes: 8);

  /// How long a request may be held back by what passes before it is
  /// reported failed, from when it was asked for (`made`), or was first
  /// seen here where that is sooner or not said: before the connector's
  /// day is up and it expires.
  static const giveUpAfter = Duration(hours: 20);

  /// How long what became of a request is kept on the device: longer than
  /// the connector hands one out, a day from when it was asked for.
  static const keptFor = Duration(days: 2);

  /// The last line of every meeting's notes.
  static const closingLine = 'Added by Claude (Duet) through MyEmail.';

  /// The reasons of MyEmail's own.
  static const timePassed = 'Its time had passed when MyEmail got it.';
  static const notAMeeting = 'It could not be made into a meeting.';

  /// What the connector keeps of a reason, and of when one went.
  static const reasonChars = 300;
  static const whenChars = 200;

  /// The notices' titles.
  static const addedTitle = 'Duet added a meeting';
  static const failedTitle = "Duet's meeting wasn't added";
  static const waitingTitle = "Duet's meetings are waiting";

  static const DuetMeetingsResult _notRun = (
    ran: false,
    took: 0,
    added: 0,
    failed: 0,
    left: 0,
    made: false,
    accountId: null,
  );

  /// The pass going in this isolate, if one is: the app's coming to the
  /// front and its own checks, or the worker's passes, may ask while one
  /// is part way through.
  static Future<DuetMeetingsResult>? _running;

  /// Take what is waiting and add it, if switched on and [every] has
  /// passed since the last time (or [force]), and no pass is going here
  /// already. [zone] is the phone's zone by its name, where the caller
  /// could ask (the app): kept for the background, which cannot, and uses
  /// the one kept while it has the phone's offsets. Never throws.
  Future<DuetMeetingsResult> run({String? zone, bool force = false}) {
    if (_running != null) {
      debugPrint('[myemail] duet meetings: a pass is going already');
      return Future.value(_notRun);
    }
    final going = _guarded(zone, force);
    _running = going;
    return going.whenComplete(() => _running = null);
  }

  Future<DuetMeetingsResult> _guarded(String? zone, bool force) async {
    try {
      return await _run(zone: zone, force: force);
    } catch (e) {
      debugPrint('[myemail] duet meetings: not run: ${e.runtimeType}');
      return _notRun;
    }
  }

  Future<DuetMeetingsResult> _run({String? zone, required bool force}) async {
    // As the device has them, as the uploader reads them.
    final settings = DuetSettings.fromJson(await _readNow(UiStateKeys.duet));
    final accountId = settings.meetingsAccountId;
    if (!settings.enabled || accountId == null) return _notRun;
    final key = (await secrets.readSecret(DuetUploader.keyName))?.trim() ?? '';
    if (key.isEmpty) return _notRun;
    // A key the connector refused, to an upload or to a take: not asked
    // with again until it is changed or Send now gets through with it.
    if (!force &&
        await DuetUploader.keyRefused(ui, key, server: settings.server)) {
      return _notRun;
    }
    // Still on this device, and its calendar one the app can write to:
    // the main calendar of an account signed in with Microsoft or Google
    // itself. Otherwise what Duet asked for waits, and expires.
    final account = (await engine.loadAccounts())
        .where((a) => a.id == accountId)
        .firstOrNull;
    if (account == null || !AccountCalendar.canRead(account)) return _notRun;

    final now = _clock();
    final last = DateTime.tryParse(
        await _readNow(UiStateKeys.duetMeetingsLastRun) ?? '');
    if (!force &&
        last != null &&
        now.difference(last) < every &&
        !now.isBefore(last)) {
      return _notRun;
    }
    await ui.writeString(UiStateKeys.duetMeetingsLastRun, now.toIso8601String());

    final phone = await _zone(zone, now);
    final device = await _device();
    final use24h = await _readNow(UiStateKeys.clock24h) != 'false';
    final base = settings.server.replaceAll(RegExp(r'/+$'), '');

    final client = _given ?? http.Client();
    var took = 0, added = 0, failed = 0;
    var made = false;
    String? heard;
    int? answered;
    final results = <Map<String, Object?>>[];
    final seen = await _readSeen();
    try {
      final takenAt = _clock();
      final taken = await _take(client, base, key, device);
      heard = taken.heard;
      answered = taken.status;
      // Kept with the uploads' word on the key, which is the same.
      if (heard == 'key') {
        await DuetUploader.noteRefused(ui, key, now, server: settings.server);
      } else if (heard == 'ok') {
        await DuetUploader.noteKeyTaken(ui);
      }
      final requests = taken.requests;
      took = requests.length;
      // Each one's first sight kept before anything is tried.
      if (requests.any((r) => !seen.containsKey(r.id))) {
        for (final r in requests) {
          seen.putIfAbsent(r.id, () => _Seen(now));
        }
        await _keepSeen(seen, now);
      }
      for (final request in requests) {
        if (_clock().difference(takenAt) >= handleFor) {
          debugPrint('[myemail] duet meetings: out of time; '
              'the rest left for later');
          break;
        }
        final record = seen.putIfAbsent(request.id, () => _Seen(now));
        // Added here before, and its report lost: reported again, and
        // neither made nor told again.
        if (record.added != null) {
          added++;
          results.add({
            'id': request.id,
            'state': 'added',
            'when': _cut(record.when ?? '', whenChars),
          });
          await _signedIn(account);
          continue;
        }
        final title =
            request.title.trim().isEmpty ? '(No title)' : request.title.trim();
        DateTime? day;
        Future<void> refused(String reason) async {
          failed++;
          results.add({
            'id': request.id,
            'state': 'failed',
            'reason': _cut(reason, reasonChars),
          });
          await _notice(
            noticeId(request.id),
            failedTitle,
            '$title: $reason',
            payload: calendarDayPayload(day ?? now),
            colour: account.colorValue,
          );
        }

        // Held back by what passes: left for a later pass, unless it was
        // asked for, or first seen here, [giveUpAfter] ago: whichever was
        // first, so the word lands before the connector's day is up.
        final since = switch (request.made) {
          final asked? when asked.isBefore(record.first) => asked,
          _ => record.first,
        };
        Future<void> held(String cause, {bool signIn = false}) async {
          if (now.difference(since) >= giveUpAfter) {
            await refused("MyEmail couldn't add it for a day: $cause.");
            return;
          }
          debugPrint('[myemail] duet meetings: one left for later: $cause');
          if (signIn) await _tellWaiting(record, account, seen, now);
        }

        try {
          // The zone kept by the app, only where it has the phone's offset
          // at this meeting's own time too: a phone taken to a zone with
          // another summer since is not read on the old one's clock.
          var here = phone.zone;
          if (here != null && phone.kept && !_keptFits(here, request)) {
            here = null;
          }
          final MeetingDraft draft;
          try {
            draft = duetMeetingDraft(
              request,
              accountId: account.id,
              deviceZone: here,
            );
          } on DuetMeetingRefused catch (e) {
            await refused(e.reason);
            continue;
          } on DuetMeetingNotYet {
            // Left for the app in front, which knows the zone.
            await held("the phone's time zone wasn't known");
            continue;
          }
          // The zone a timed one named, said after its times where it is
          // not the phone's own; never one after a whole day.
          final there = draft.allDay || request.timeZone == null
              ? null
              : knownZone(request.timeZone!);
          final named = there != null && there != here ? there : null;
          day = phoneDayOf(draft);
          if (!endOf(draft).isAfter(now)) {
            await refused(timePassed);
            continue;
          }
          // The calendars' own check, made here so that what they throw
          // for it is never mistaken for anything else.
          if (draft.problem != null) {
            await refused(notAMeeting);
            continue;
          }
          final when = whenOf(draft, named: named, use24h: use24h);
          try {
            await engine.createMeeting(draft);
          } catch (e) {
            final reason = reasonFor(e, problem: draft.problem);
            if (reason != null) {
              await refused(reason);
            } else {
              // A sign-in to redo does not pass by itself: Ron is told.
              await held(causeOf(e), signIn: e is NeedsSignIn);
            }
            continue;
          }
          // Kept before it is reported or told, so a report lost is not
          // followed by a second meeting or a second notice.
          record
            ..added = now
            ..when = when;
          await _keepSeen(seen, now);
          added++;
          made = true;
          await _signedIn(account);
          results.add({
            'id': request.id,
            'state': 'added',
            'when': _cut(when, whenChars),
          });
          await _notice(
            noticeId(request.id),
            addedTitle,
            '${draft.title} · $when',
            payload: calendarDayPayload(day),
            colour: account.colorValue,
          );
        } catch (e) {
          // Anything not foreseen: this one left, and the rest still
          // worked on.
          debugPrint('[myemail] duet meetings: one not worked on: '
              '${e.runtimeType}');
          try {
            await held('something went wrong in MyEmail');
          } catch (_) {
            // Left, then.
          }
        }
      }
    } catch (e) {
      // What was done is still reported; the rest is handed out again.
      debugPrint('[myemail] duet meetings: stopped: ${e.runtimeType}');
    } finally {
      // Every result in one call. One that does not arrive is harmless:
      // the request is handed out again, and what was added is kept here.
      if (results.isNotEmpty) {
        await _report(client, base, key, device, results);
      }
      if (_given == null) client.close();
      if (heard != null) {
        await _keepStatus(heard, now, made: made, status: answered);
      }
    }
    // Left: taken, and neither added nor reported failed, so handed out
    // again once this device's time with them is up.
    final left = took - added - failed;
    debugPrint('[myemail] duet meetings: took $took, added $added, '
        'failed $failed, left $left');
    return (
      ran: true,
      took: took,
      added: added,
      failed: failed,
      left: left,
      made: made,
      accountId: account.id,
    );
  }

  /// What the connector hands out, and how it answered ([heard] and
  /// [status], as [DuetMeetingsStatus] has them): none where it would not
  /// answer, or answered otherwise.
  Future<({List<DuetMeetingRequest> requests, String heard, int? status})>
      _take(
    http.Client client,
    String base,
    String key,
    String device,
  ) async {
    final response = await _post(client, base, key, {
      'action': 'take',
      'device': device,
    });
    if (response == null) {
      debugPrint('[myemail] duet meetings: the connector did not answer');
      return (
        requests: const <DuetMeetingRequest>[],
        heard: 'silent',
        status: null,
      );
    }
    if (response.statusCode != 200) {
      debugPrint('[myemail] duet meetings: the connector answered HTTP '
          '${response.statusCode}');
      return (
        requests: const <DuetMeetingRequest>[],
        heard: response.statusCode == 401 || response.statusCode == 403
            ? 'key'
            : 'error',
        status: response.statusCode,
      );
    }
    Object? json;
    try {
      json = jsonDecode(response.body);
    } on FormatException {
      json = null;
    }
    final list = json is Map ? json['requests'] : null;
    if (list is! List) {
      return (
        requests: const <DuetMeetingRequest>[],
        heard: 'ok',
        status: 200,
      );
    }
    return (
      requests: [
        for (final item in list) ?DuetMeetingRequest.fromJson(item),
      ].take(perTake).toList(),
      heard: 'ok',
      status: 200,
    );
  }

  Future<void> _report(
    http.Client client,
    String base,
    String key,
    String device,
    List<Map<String, Object?>> results,
  ) async {
    final response = await _post(client, base, key, {
      'action': 'report',
      'device': device,
      'results': results,
    });
    if (response?.statusCode != 200) {
      debugPrint('[myemail] duet meetings: report not taken '
          '(${response == null ? 'no answer' : 'HTTP ${response.statusCode}'})');
    }
  }

  /// The connector's answer, or null where none came. Never throws.
  Future<http.Response?> _post(
    http.Client client,
    String base,
    String key,
    Map<String, Object?> body,
  ) async {
    try {
      return await client
          .post(
            Uri.parse('$base/api/meetings'),
            headers: {
              'Content-Type': 'application/json',
              'X-MyEmail-Upload-Key': key,
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 60));
    } catch (_) {
      return null;
    }
  }

  /// Said to Ron. Never throws.
  Future<void> _notice(
    int id,
    String title,
    String body, {
    required String payload,
    int? colour,
  }) async {
    try {
      await notifier.showMeetingNotice(
        id: id,
        title: title,
        body: body,
        payload: payload,
        colour: colour,
      );
    } catch (e) {
      debugPrint('[myemail] duet meetings: notice not shown: ${e.runtimeType}');
    }
  }

  /// Ron told that Duet's meetings wait for [account]'s sign-in, unless he
  /// was told for this request before, on a later pass, or by the app or
  /// the background. One notice for the account, the latest in the place
  /// of any before it; a tap opens the account's settings, where Sign in
  /// again is.
  Future<void> _tellWaiting(
    _Seen record,
    Account account,
    Map<String, _Seen> seen,
    DateTime now,
  ) async {
    if (record.told) return;
    record.told = true;
    // Kept before it is said, so it is never said twice.
    await _keepSeen(seen, now);
    await _notice(
      waitingNoticeId(account.id),
      waitingTitle,
      '${account.displayName} needs Sign in again',
      payload: passwordPayload(account.id),
      colour: account.colorValue,
    );
  }

  /// [account]'s notice that Duet's meetings wait for its sign-in taken
  /// back: a meeting was made for it, so the sign-in works. Never throws.
  Future<void> _signedIn(Account account) async {
    try {
      await notifier.cancelReminder(waitingNoticeId(account.id));
    } catch (e) {
      debugPrint('[myemail] duet meetings: notice not taken back: '
          '${e.runtimeType}');
    }
  }

  /// What became of the requests this device has seen, as the device has
  /// it.
  Future<Map<String, _Seen>> _readSeen() async {
    try {
      final j = jsonDecode(await _readNow(UiStateKeys.duetMeetingsSeen) ?? '{}');
      if (j is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in j.entries)
          if (key is String) key: ?_Seen.fromJson(value),
      };
    } on FormatException {
      return {};
    }
  }

  /// [seen] kept, with what the app or the background kept meanwhile
  /// joined into it, and those older than [keptFor] gone. Never throws.
  Future<void> _keepSeen(Map<String, _Seen> seen, DateTime now) async {
    try {
      for (final MapEntry(:key, :value) in (await _readSeen()).entries) {
        final own = seen[key];
        if (own == null) {
          seen[key] = value;
        } else {
          own.join(value);
        }
      }
      seen.removeWhere((_, s) => now.difference(s.last).abs() > keptFor);
      await ui.writeString(
        UiStateKeys.duetMeetingsSeen,
        jsonEncode({
          for (final MapEntry(:key, :value) in seen.entries)
            key: value.toJson(),
        }),
      );
    } catch (e) {
      debugPrint('[myemail] duet meetings: not kept: ${e.runtimeType}');
    }
  }

  /// How the connector last answered ([heard], as [DuetMeetingsStatus]
  /// has it, and its [status]), and when a meeting was last added, for the
  /// Duet screen. Written only where it changes. Never throws.
  Future<void> _keepStatus(
    String heard,
    DateTime now, {
    required bool made,
    int? status,
  }) async {
    try {
      final before =
          DuetMeetingsStatus.from(await _readNow(UiStateKeys.duetMeetingsStatus));
      if (!made && heard == 'ok' && before?.heard == 'ok') return;
      final added = made ? now : before?.added;
      await ui.writeString(
        UiStateKeys.duetMeetingsStatus,
        jsonEncode({
          'heard': heard,
          if (heard == 'error') 'status': ?status,
          'at': now.toIso8601String(),
          'added': ?added?.toIso8601String(),
        }),
      );
    } catch (e) {
      debugPrint('[myemail] duet meetings: status not kept: ${e.runtimeType}');
    }
  }

  /// The notice's id for a request: the same for the same request in the
  /// app and the background, so a later word about it takes the earlier
  /// one's place.
  static int noticeId(String requestId) => _fnv('duet-meeting:$requestId');

  /// The id of the notice that an account's sign-in holds Duet's meetings
  /// back: one for the account, whichever request it was for.
  static int waitingNoticeId(String accountId) =>
      _fnv('duet-waiting:$accountId');

  /// FNV-1a, not `hashCode`, which Dart does not promise to keep between
  /// runs.
  static int _fnv(String text) {
    var h = 0x811c9dc5;
    for (final c in text.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h & 0x7fffffff;
  }

  /// The phone's zone: [given] where the caller could ask and it is a zone
  /// MyEmail knows (by [knownZone]: "GMT" is UTC), kept for the
  /// background; otherwise the one kept, while it still has the phone's
  /// offset now, so a phone taken to another zone since is not read on the
  /// old one's clock, and [kept] says to try it at each meeting's own time
  /// too. Null where neither will do: the times are then the phone's own,
  /// and go as UTC.
  Future<({String? zone, bool kept})> _zone(String? given, DateTime now) async {
    final kept = await _readNow(UiStateKeys.deviceZone);
    final known = given == null ? null : knownZone(given.trim());
    if (known != null) {
      if (known != kept) await ui.writeString(UiStateKeys.deviceZone, known);
      return (zone: known, kept: false);
    }
    final own = kept == null ? null : knownZone(kept);
    return (zone: own != null && zoneFits(own, now) ? own : null, kept: true);
  }

  /// Whether the clock in [zone] reads [wall]'s figures at the instant the
  /// phone's own clock does.
  static bool zoneFits(String zone, DateTime wall) {
    try {
      final local =
          DateTime(wall.year, wall.month, wall.day, wall.hour, wall.minute);
      return instantIn(local, zone).isAtSameMomentAs(local);
    } catch (_) {
      return false;
    }
  }

  /// Whether the zone kept, [zone], has the phone's offset at [request]'s
  /// start: a whole day's at its midday, as a midnight some zones skip is
  /// no test. One whose start cannot be read is refused for that anyway.
  static bool _keptFits(String zone, DuetMeetingRequest request) {
    final start = request.allDay ? _day(request.start) : _time(request.start);
    if (start == null) return true;
    return zoneFits(
      zone,
      request.allDay
          ? DateTime(start.year, start.month, start.day, 12)
          : start,
    );
  }

  /// This device's name to the connector, made the first time.
  Future<String> _device() async {
    final kept = (await _readNow(UiStateKeys.duetDevice))?.trim() ?? '';
    if (kept.isNotEmpty) return kept;
    final random = Random.secure();
    final made = base64Url
        .encode([for (var i = 0; i < 16; i++) random.nextInt(256)])
        .replaceAll('=', '');
    await ui.writeString(UiStateKeys.duetDevice, made);
    return made;
  }

  /// [key] as the device has it now, or as this copy has it where the
  /// device will not say: [run] never throws.
  Future<String?> _readNow(String key) async {
    try {
      return await ui.readFresh(key);
    } catch (_) {
      return ui.readString(key);
    }
  }

  static String _cut(String text, int chars) =>
      text.length <= chars ? text : text.substring(0, chars);

  /// Why [e] stops a meeting for good, in plain words, or null for what
  /// passes: no connection, a server in trouble, a throttle, Graph's
  /// timeout (408) or clash (409), a sign-in to redo (or an
  /// administrator's consent), or anything not known to be final. Never
  /// the server's own text. [problem] is the meeting's own, as the
  /// calendars' check refuses it.
  static String? reasonFor(Object e, {String? problem}) => switch (e) {
        CalendarNotTaken(throttled: true) => null,
        CalendarNotTaken(status: 408 || 409) => null,
        CalendarNotTaken() || CalendarRefused() =>
          'The calendar refused it.',
        CalendarUnavailable() =>
          "That account's calendar can't take meetings from MyEmail.",
        // That check's, alone: a RangeError from a slip in the code is an
        // ArgumentError too.
        ArgumentError(:final message)
            when e is! RangeError && problem != null && message == problem =>
          notAMeeting,
        _ => null,
      };

  /// What held a meeting back, in a few plain words, for the reason given
  /// when it has been held back for a day.
  static String causeOf(Object e) => switch (e) {
        NeedsSignIn() => 'the account needed Sign in again',
        CalendarNotTaken() => 'the calendar was busy',
        ConnectionFailed() => "the calendar couldn't be reached",
        _ => 'something went wrong in MyEmail',
      };
}

/// What became of a request on this device: when it was first seen, when
/// it was added and what its `when` said, and whether Ron was told it
/// waits for a sign-in.
class _Seen {
  _Seen(this.first);

  DateTime first;
  DateTime? added;
  String? when;
  bool told = false;

  /// The last that happened to it, which it is kept from.
  DateTime get last => added ?? first;

  /// What [other] knows of the same request joined in.
  void join(_Seen other) {
    if (other.first.isBefore(first)) first = other.first;
    if (added == null && other.added != null) {
      added = other.added;
      when = other.when;
    }
    told = told || other.told;
  }

  Map<String, Object?> toJson() => {
        'first': first.toIso8601String(),
        'added': ?added?.toIso8601String(),
        'when': ?when,
        if (told) 'told': true,
      };

  static _Seen? fromJson(Object? json) {
    if (json is! Map) return null;
    final first = DateTime.tryParse('${json['first']}');
    if (first == null) return null;
    final when = json['when'];
    return _Seen(first)
      ..added = DateTime.tryParse('${json['added']}')
      ..when = when is String ? when : null
      ..told = json['told'] == true;
  }
}

/// What the Duet screen says of the meetings: how the connector answered
/// the last ask ([heard]: "ok"; "key" where it refused the upload key, a
/// 401 or 403; "error" for any other answer but 200, its HTTP [status]
/// with it; "silent" where none came, no connection or no answer in time)
/// and when ([at]), and when this device last added one ([added]).
@immutable
class DuetMeetingsStatus {
  const DuetMeetingsStatus({
    required this.heard,
    this.status,
    this.at,
    this.added,
  });

  final String heard;
  final int? status;
  final DateTime? at;
  final DateTime? added;

  /// As [UiStateKeys.duetMeetingsStatus] keeps it; null for none.
  static DuetMeetingsStatus? from(String? text) {
    if (text == null) return null;
    try {
      final j = jsonDecode(text);
      if (j is! Map) return null;
      return DuetMeetingsStatus(
        heard: '${j['heard'] ?? ''}',
        status: j['status'] is int ? j['status'] as int : null,
        at: DateTime.tryParse('${j['at'] ?? ''}'),
        added: DateTime.tryParse('${j['added'] ?? ''}'),
      );
    } on FormatException {
      return null;
    }
  }
}

/// What [request] becomes on [accountId]'s main calendar: its title; its
/// times on the phone's clock with the phone's zone ([deviceZone]) beside
/// them, as New meeting sends them, where it names no zone or the phone's
/// own; where it names another, the instants they are there, in UTC,
/// which every calendar takes (Graph's list of zone names lacks many, as
/// Europe/Rome); a whole day on the phone's clock whatever it names, as
/// New meeting has one, with its last day as the calendars' code takes it;
/// its reminder and how it shows, its place, and its notes with
/// [DuetMeetings.closingLine] under them. Nobody on it and not held
/// online, ever. Throws [DuetMeetingRefused] for one that cannot be read,
/// and [DuetMeetingNotYet] for a whole day while the phone's zone is not
/// known: a whole day in UTC shows in Outlook as hours across two days.
MeetingDraft duetMeetingDraft(
  DuetMeetingRequest request, {
  required String accountId,
  String? deviceZone,
}) {
  final title = request.title.trim();
  if (title.isEmpty) throw const DuetMeetingRefused('It had no title.');
  final named = request.allDay ? null : request.timeZone;
  final there = named == null
      ? null
      : knownZone(named) ??
          (throw const DuetMeetingRefused(
              "Its time zone isn't one MyEmail knows."));
  var start = request.allDay ? _day(request.start) : _time(request.start);
  var end = request.allDay ? _day(request.end) : _time(request.end);
  if (start == null || end == null) {
    throw const DuetMeetingRefused('Its start or end could not be read.');
  }
  if (request.allDay ? end.isBefore(start) : !end.isAfter(start)) {
    throw const DuetMeetingRefused('It ends before it starts.');
  }
  if (request.allDay && deviceZone == null) throw const DuetMeetingNotYet();
  var zone = deviceZone;
  if (there != null && there != deviceZone) {
    start = instantIn(start, there).toUtc();
    end = instantIn(end, there).toUtc();
    zone = 'UTC';
  }
  final notes = request.notes?.trim() ?? '';
  // The connector always says; Outlook's own where it did not.
  final minutes = request.reminderMinutes ?? (request.allDay ? 1080 : 15);
  return MeetingDraft(
    accountId: accountId,
    title: title,
    // The times as figures on the clock of the zone they are in, with its
    // name beside them. A whole day is its first and last day, both at
    // midnight, as the draft has them; the day after the last goes on the
    // wire.
    start: start,
    end: end,
    allDay: request.allDay,
    timeZone: zone,
    location: request.location?.trim() ?? '',
    notes: notes.isEmpty
        ? DuetMeetings.closingLine
        : '$notes\n\n${DuetMeetings.closingLine}',
    reminder: Reminder.before(minutes.clamp(0, 20160)),
    showAs: switch (request.showAs) {
      'free' => EventShowAs.free,
      'tentative' => EventShowAs.tentative,
      'oof' => EventShowAs.outOfOffice,
      'workingElsewhere' => EventShowAs.workingElsewhere,
      _ => EventShowAs.busy,
    },
    // One event however often it is tried: the calendar answers a
    // transaction id it has seen with the event it made then.
    transactionId: request.id,
  );
}

/// [name] as MyEmail knows it, or null for one it does not. An old name in
/// [oldZoneNames] is its modern one; any other name the zone database has
/// for a zone ("US/Hawaii", "Japan") is taken as it is.
String? knownZone(String name) {
  final modern = oldZoneNames[name] ?? name;
  return modern == 'UTC' || isTimeZone(modern, links: true) ? modern : null;
}

/// Old names of zones, which browsers and Node still take, and the modern
/// name of each, as the connector keeps them too: the phone's own name
/// for its zone is kept by the modern one, and "GMT" is UTC.
const oldZoneNames = {
  'Asia/Calcutta': 'Asia/Kolkata',
  'Europe/Kiev': 'Europe/Kyiv',
  'Asia/Saigon': 'Asia/Ho_Chi_Minh',
  'Asia/Katmandu': 'Asia/Kathmandu',
  'Asia/Rangoon': 'Asia/Yangon',
  'US/Eastern': 'America/New_York',
  'US/Central': 'America/Chicago',
  'US/Mountain': 'America/Denver',
  'US/Pacific': 'America/Los_Angeles',
  'Asia/Tel_Aviv': 'Asia/Jerusalem',
  'Israel': 'Asia/Jerusalem',
  'GB': 'Europe/London',
  'Etc/UTC': 'UTC',
  'GMT': 'UTC',
};

/// The instant [draft] ends: a whole day at the midnight after its last
/// day, on the clock of its zone, or the phone's where it has none.
DateTime endOf(MeetingDraft draft) =>
    _instantOf(draft, draft.allDay ? dayAfter(draft.end) : draft.end);

/// The instant [t], one of [draft]'s times, stands for: on the clock of its
/// zone, or the phone's where it has none.
DateTime _instantOf(MeetingDraft draft, DateTime t) {
  final zone = draft.timeZone;
  return zone == null ? t : instantIn(t, zone);
}

/// The day [draft] starts on the phone's calendar: a whole day's first
/// day, and a meeting's day where its start falls on the phone's clock.
DateTime phoneDayOf(MeetingDraft draft) {
  final start =
      draft.allDay ? draft.start : _instantOf(draft, draft.start).toLocal();
  return DateTime(start.year, start.month, start.day);
}

/// When [draft] is, in the phone's words, for the connector's `when` and
/// the notice: "Sat 19 Dec 2026, 10:00–10:30 (America/New_York)". [named]
/// is the zone a timed request named where it is not the phone's own: the
/// times on its clock, and its name after them.
String whenOf(MeetingDraft draft, {String? named, required bool use24h}) {
  String date(DateTime d) =>
      '${_weekdays[d.weekday - 1]} ${d.day} ${_months[d.month - 1]} ${d.year}';
  String clock(DateTime t) => formatClock(t, use24h: use24h);
  bool sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
  final there = draft.allDay ? null : named;
  final s = there == null
      ? draft.start
      : wallClockIn(_instantOf(draft, draft.start), there);
  final e = there == null
      ? draft.end
      : wallClockIn(_instantOf(draft, draft.end), there);
  final when = draft.allDay
      ? sameDay(s, e)
          ? '${date(s)}, all day'
          : '${date(s)} – ${date(e)}, all day'
      : sameDay(s, e)
          ? '${date(s)}, ${clock(s)}–${clock(e)}'
          : '${date(s)}, ${clock(s)} – ${date(e)}, ${clock(e)}';
  return there == null ? when : '$when ($there)';
}

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

final _dayForm = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final _timeForm =
    RegExp(r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::00(?:\.0+)?)?$');

/// "2026-12-19" as that day at midnight; null for anything else, or a day
/// no calendar has (the 30th of February).
DateTime? _day(String text) {
  final m = _dayForm.firstMatch(text.trim());
  if (m == null) return null;
  return _real(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
}

/// "2026-12-19T10:00" as those figures; null for anything else.
DateTime? _time(String text) {
  final m = _timeForm.firstMatch(text.trim());
  if (m == null) return null;
  final hour = int.parse(m[4]!), minute = int.parse(m[5]!);
  if (hour > 23 || minute > 59) return null;
  final day = _real(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  return day == null
      ? null
      : DateTime(day.year, day.month, day.day, hour, minute);
}

DateTime? _real(int year, int month, int day) {
  if (month < 1 || month > 12 || day < 1) return null;
  final d = DateTime(year, month, day);
  return d.year == year && d.month == month && d.day == day ? d : null;
}

/// [DuetMeetings.run] where something should not wait on it or fail with
/// it: the background passes and the app's coming to the front, beside
/// `sendToDuetIfDue`. [zone] as [DuetMeetings.run] takes it. After any
/// meeting is made, [afterAdding] is told its account, so its calendar is
/// read again, as after New meeting, and the meeting shows. [client]
/// and [clock] are a test's own.
Future<void> takeDuetMeetingsIfDue(
  MailEngine engine,
  UiStateStore ui,
  CredentialStore secrets,
  MailNotifier notifier, {
  String? zone,
  Future<void> Function(String accountId)? afterAdding,
  http.Client? client,
  DateTime Function()? clock,
}) async {
  try {
    final result = await DuetMeetings(
      engine: engine,
      ui: ui,
      secrets: secrets,
      notifier: notifier,
      client: client,
      clock: clock,
    ).run(zone: zone);
    if (result.made && result.accountId != null) {
      await afterAdding?.call(result.accountId!);
    }
  } catch (e) {
    debugPrint('[myemail] duet meetings: ${e.runtimeType}');
  }
}

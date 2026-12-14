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
/// requests it [took], [added] and reported [failed], and how many it
/// [left] for a later pass; and the account they went to.
typedef DuetMeetingsResult = ({
  bool ran,
  int took,
  int added,
  int failed,
  int left,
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
/// answered with the event the first made. Ron is told of each added, and
/// each failed, and once of each held up for a sign-in to redo.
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

  /// The last line of every meeting's notes.
  static const closingLine = 'Added by Claude (Duet) through MyEmail.';

  /// The reason for a meeting whose end had passed.
  static const timePassed = 'Its time had passed when MyEmail got it.';

  /// What the connector keeps of a reason, and of when one went.
  static const reasonChars = 300;
  static const whenChars = 200;

  /// The notices' titles.
  static const addedTitle = 'Duet added a meeting';
  static const failedTitle = "Duet's meeting wasn't added";
  static const waitingTitle = "Duet's meeting is waiting";

  /// How long a request told of as waiting for a sign-in is remembered:
  /// longer than the connector hands one out, a day from when it was
  /// asked for.
  static const toldFor = Duration(days: 2);

  static const DuetMeetingsResult _notRun = (
    ran: false,
    took: 0,
    added: 0,
    failed: 0,
    left: 0,
    accountId: null,
  );

  /// Take what is waiting and add it, if switched on and [every] has
  /// passed since the last time (or [force]). [zone] is the phone's zone by
  /// its IANA name, where the caller could ask (the app): kept for the
  /// background, which cannot, and uses the one kept while it still has
  /// the phone's offset. Never throws.
  Future<DuetMeetingsResult> run({String? zone, bool force = false}) async {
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

    final deviceZone = await _zone(zone, now);
    final device = await _device();
    final use24h = await _readNow(UiStateKeys.clock24h) != 'false';
    final base = settings.server.replaceAll(RegExp(r'/+$'), '');

    final client = _given ?? http.Client();
    var took = 0, added = 0, failed = 0;
    final results = <Map<String, Object?>>[];
    try {
      final requests = await _take(client, base, key, device);
      took = requests.length;
      for (final request in requests) {
        final title =
            request.title.trim().isEmpty ? '(No title)' : request.title.trim();
        Future<void> refused(String reason, {DateTime? day}) async {
          failed++;
          results.add({
            'id': request.id,
            'state': 'failed',
            'reason': _cut(reason, reasonChars),
          });
          await _notice(
            request.id,
            failedTitle,
            '$title: $reason',
            day: day ?? now,
            colour: account.colorValue,
          );
        }

        final MeetingDraft draft;
        try {
          draft = duetMeetingDraft(
            request,
            accountId: account.id,
            deviceZone: deviceZone,
          );
        } on DuetMeetingRefused catch (e) {
          await refused(e.reason);
          continue;
        } on DuetMeetingNotYet {
          // Left for the app in front, which knows the zone.
          debugPrint('[myemail] duet meetings: one left for later: '
              'the zone is not known');
          continue;
        }
        // Never a zone after a whole day: it is the phone's own.
        final named = !draft.allDay && request.timeZone != null
            ? draft.timeZone
            : null;
        final day = phoneDayOf(draft);
        if (!endOf(draft).isAfter(now)) {
          await refused(timePassed, day: day);
          continue;
        }
        try {
          await engine.createMeeting(draft);
        } catch (e) {
          final reason = reasonFor(e);
          if (reason == null) {
            // Not reported: tried again once the connector hands it out
            // again.
            debugPrint('[myemail] duet meetings: one left for later: '
                '${e.runtimeType}');
            // A sign-in to redo does not pass by itself: Ron is told,
            // once for each request.
            if (e is NeedsSignIn) await _tellWaiting(request.id, account, now);
          } else {
            await refused(reason, day: day);
          }
          continue;
        }
        added++;
        final when = whenOf(draft, named: named, use24h: use24h);
        results.add({
          'id': request.id,
          'state': 'added',
          'when': _cut(when, whenChars),
        });
        await _notice(
          request.id,
          addedTitle,
          '${draft.title} · $when',
          day: day,
          colour: account.colorValue,
        );
      }
    } catch (e) {
      // What was done is still reported; the rest is handed out again.
      debugPrint('[myemail] duet meetings: stopped: ${e.runtimeType}');
    } finally {
      // Every result in one call. One that does not arrive is harmless:
      // the request is handed out again, and the calendar answers its
      // transaction id with the event already made.
      if (results.isNotEmpty) {
        await _report(client, base, key, device, results);
      }
      if (_given == null) client.close();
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
      accountId: account.id,
    );
  }

  /// What the connector hands out: none where it would not answer, or
  /// answered otherwise.
  Future<List<DuetMeetingRequest>> _take(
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
      return const [];
    }
    if (response.statusCode != 200) {
      debugPrint('[myemail] duet meetings: the connector answered HTTP '
          '${response.statusCode}');
      return const [];
    }
    Object? json;
    try {
      json = jsonDecode(response.body);
    } on FormatException {
      json = null;
    }
    final list = json is Map ? json['requests'] : null;
    if (list is! List) return const [];
    return [
      for (final item in list) ?DuetMeetingRequest.fromJson(item),
    ].take(perTake).toList();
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

  /// Said to Ron. A tap opens the calendar on [day].
  Future<void> _notice(
    String requestId,
    String title,
    String body, {
    required DateTime day,
    int? colour,
  }) async {
    try {
      await notifier.showMeetingNotice(
        id: noticeId(requestId),
        title: title,
        body: body,
        payload: calendarDayPayload(day),
        colour: colour,
      );
    } catch (e) {
      debugPrint('[myemail] duet meetings: notice not shown: ${e.runtimeType}');
    }
  }

  /// Ron told that [requestId] waits for [account]'s sign-in, unless he
  /// was told before: on a later pass, or by the app or the background.
  /// The record of those told is kept for [toldFor], and pruned as it is
  /// written.
  Future<void> _tellWaiting(
    String requestId,
    Account account,
    DateTime now,
  ) async {
    final told = await _readTold();
    if (told.containsKey(requestId)) return;
    told.removeWhere((_, at) => now.difference(at).abs() > toldFor);
    told[requestId] = now;
    // Kept before it is said, so it is never said twice.
    await ui.writeString(
      UiStateKeys.duetMeetingsTold,
      jsonEncode({
        for (final MapEntry(:key, :value) in told.entries)
          key: value.toIso8601String(),
      }),
    );
    try {
      await notifier.showMeetingNotice(
        id: noticeId(requestId),
        title: waitingTitle,
        body: '${account.displayName} needs Sign in again',
        // The account's settings, where Sign in again is.
        payload: passwordPayload(account.id),
        colour: account.colorValue,
      );
    } catch (e) {
      debugPrint('[myemail] duet meetings: notice not shown: ${e.runtimeType}');
    }
  }

  /// The requests told of as waiting for a sign-in, and when, as the
  /// device has them.
  Future<Map<String, DateTime>> _readTold() async {
    try {
      final j = jsonDecode(await _readNow(UiStateKeys.duetMeetingsTold) ?? '{}');
      if (j is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in j.entries)
          if (key is String) key: ?DateTime.tryParse('$value'),
      };
    } on FormatException {
      return {};
    }
  }

  /// The notice's id for a request: the same for the same request in the
  /// app and the background, so a later word about it takes the earlier
  /// one's place. FNV-1a, not `hashCode`, which Dart does not promise to
  /// keep between runs.
  static int noticeId(String requestId) {
    var h = 0x811c9dc5;
    for (final c in 'duet-meeting:$requestId'.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h & 0x7fffffff;
  }

  /// The phone's zone: [given] where the caller could ask, kept for the
  /// background; otherwise the one kept, while it still has the phone's
  /// offset now, so a phone taken to another zone since is not read on
  /// the old one's clock. Null where neither will do: the times are then
  /// the phone's own, and go as UTC.
  Future<String?> _zone(String? given, DateTime now) async {
    final kept = await _readNow(UiStateKeys.deviceZone);
    if (given != null && given.isNotEmpty) {
      if (given != kept) await ui.writeString(UiStateKeys.deviceZone, given);
      return given;
    }
    if (kept == null || kept.isEmpty) return null;
    return zoneHasOffsetNow(kept, now) ? kept : null;
  }

  /// Whether the clock in [zone] reads what the phone's reads at [now].
  static bool zoneHasOffsetNow(String zone, DateTime now) {
    try {
      final wall = DateTime(now.year, now.month, now.day, now.hour, now.minute);
      return instantIn(wall, zone).isAtSameMomentAs(wall);
    } catch (_) {
      return false;
    }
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
  /// passes: no connection, a server in trouble, a throttle, a sign-in to
  /// redo (or an administrator's consent), or anything not known to be
  /// final. Never the server's own text.
  static String? reasonFor(Object e) => switch (e) {
        CalendarNotTaken(throttled: true) => null,
        CalendarNotTaken() || CalendarRefused() =>
          'The calendar refused it.',
        CalendarUnavailable() =>
          "That account's calendar can't take meetings from MyEmail.",
        ArgumentError() => 'It could not be made into a meeting.',
        _ => null,
      };
}

/// What [request] becomes on [accountId]'s main calendar: its title, its
/// times on the clock of the zone it names, or the phone's ([deviceZone])
/// where it names none, a whole day on the phone's clock whatever it
/// names, as New meeting has one, with its last day as the calendars' code
/// takes it, its reminder and how it shows, its place, and its notes with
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
  final String? zone;
  if (named != null) {
    zone = knownZone(named) ??
        (throw const DuetMeetingRefused(
            "Its time zone isn't one MyEmail knows."));
  } else {
    zone = deviceZone;
  }
  final start = request.allDay ? _day(request.start) : _time(request.start);
  final end = request.allDay ? _day(request.end) : _time(request.end);
  if (start == null || end == null) {
    throw const DuetMeetingRefused('Its start or end could not be read.');
  }
  if (request.allDay ? end.isBefore(start) : !end.isAfter(start)) {
    throw const DuetMeetingRefused('It ends before it starts.');
  }
  if (request.allDay && zone == null) throw const DuetMeetingNotYet();
  final notes = request.notes?.trim() ?? '';
  // The connector always says; Outlook's own where it did not.
  final minutes = request.reminderMinutes ?? (request.allDay ? 1080 : 15);
  return MeetingDraft(
    accountId: accountId,
    title: title,
    // The times as figures on the clock of the zone they are in, with its
    // name beside them, as New meeting sets one in another zone. A whole
    // day is its first and last day, both at midnight, as the draft has
    // them; the day after the last goes on the wire.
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

/// [name] as the phone's zone list has it, or null for one it does not
/// know. An old name ([oldZoneNames]) is its modern one, which is also what
/// Graph is given.
String? knownZone(String name) {
  final modern = oldZoneNames[name] ?? name;
  return modern == 'UTC' || isTimeZone(modern) ? modern : null;
}

/// Old names of zones, which browsers and Node still take, and the modern
/// name of each: the phone's zone list has only the modern ones. The
/// connector keeps the same table, so these seldom reach the phone.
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
DateTime endOf(MeetingDraft draft) {
  final end = draft.allDay ? dayAfter(draft.end) : draft.end;
  final zone = draft.timeZone;
  return zone == null ? end : instantIn(end, zone);
}

/// The day [draft] starts on the phone's calendar: a whole day's first
/// day, and a meeting's day where its start falls on the phone's clock.
DateTime phoneDayOf(MeetingDraft draft) {
  final zone = draft.timeZone;
  final start = draft.allDay || zone == null
      ? draft.start
      : instantIn(draft.start, zone).toLocal();
  return DateTime(start.year, start.month, start.day);
}

/// When [draft] is, in the phone's words, for the connector's `when` and
/// the notice: "Sat 19 Dec 2026, 10:00–10:30 (America/New_York)". [named]
/// is the zone a timed request named, said after the times; none where
/// they are the phone's own.
String whenOf(MeetingDraft draft, {String? named, required bool use24h}) {
  String date(DateTime d) =>
      '${_weekdays[d.weekday - 1]} ${d.day} ${_months[d.month - 1]} ${d.year}';
  String clock(DateTime t) => formatClock(t, use24h: use24h);
  bool sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
  final s = draft.start, e = draft.end;
  final when = draft.allDay
      ? sameDay(s, e)
          ? '${date(s)}, all day'
          : '${date(s)} – ${date(e)}, all day'
      : sameDay(s, e)
          ? '${date(s)}, ${clock(s)}–${clock(e)}'
          : '${date(s)}, ${clock(s)} – ${date(e)}, ${clock(e)}';
  return named == null ? when : '$when ($named)';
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
/// meeting is added, [afterAdding] is told its account, so its calendar
/// is read again, as after New meeting, and the meeting shows. [client]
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
    if (result.added > 0 && result.accountId != null) {
      await afterAdding?.call(result.accountId!);
    }
  } catch (e) {
    debugPrint('[myemail] duet meetings: ${e.runtimeType}');
  }
}

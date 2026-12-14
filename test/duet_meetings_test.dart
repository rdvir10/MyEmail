import 'dart:convert';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:myemail/data/auth/microsoft_oauth.dart' show SignInNeedsConsent;
import 'package:myemail/data/auth/oauth_token.dart';
import 'package:myemail/data/calendar/calendar_not_taken.dart';
import 'package:myemail/data/calendar/google_calendar_api.dart';
import 'package:myemail/data/calendar/internet_calendars.dart';
import 'package:myemail/data/credential_store.dart';
import 'package:myemail/data/duet/duet_meetings.dart';
import 'package:myemail/data/duet/duet_uploader.dart';
import 'package:myemail/data/graph/graph_calendar_api.dart';
import 'package:myemail/data/mail_engine.dart';
import 'package:myemail/data/notifications/mail_notifier.dart';
import 'package:myemail/data/sample/sample_mail_engine.dart';
import 'package:myemail/data/sync/background_worker.dart'
    show readCalendarAfterDuet;
import 'package:myemail/data/sync/pass_signal.dart';
import 'package:myemail/data/ui_state_store.dart';
import 'package:myemail/data/widget/home_screen_surface.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/calendar_event.dart'
    show CalendarEvent, EventShowAs;
import 'package:myemail/domain/duet_settings.dart';
import 'package:myemail/domain/meeting.dart';
import 'package:myemail/domain/meeting_alerts.dart' show calendarDayPayload;
import 'package:myemail/domain/password_expiry.dart' show passwordPayload;
import 'package:myemail/domain/time_zones.dart' show allTimeZones;
import 'package:myemail/state/duet_providers.dart';
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/settings/duet_screen.dart';

/// The sample engine, with meetings that fail as a test says: by title;
/// and the calendars it was asked to read, by account.
class _Calendar extends SampleMailEngine {
  final Map<String, Object> failing = {};
  final List<String> read = [];

  @override
  Future<CreatedMeeting> createMeeting(MeetingDraft meeting) async {
    final fail = failing[meeting.title];
    if (fail != null) throw fail;
    return super.createMeeting(meeting);
  }

  @override
  Future<List<CalendarEvent>> calendarEvents(
    String accountId,
    DateTime start,
    DateTime end,
  ) {
    read.add(accountId);
    return super.calendarEvents(accountId, start, end);
  }
}

Future<Account> _hadcoOn(SampleMailEngine engine) => engine.addOAuthAccount(
      displayName: 'Hadco',
      emailAddress: 'rdvir@hadco-metal.com',
      provider: MailProvider.outlook,
      token: OAuthToken(
        accessToken: 'a',
        refreshToken: 'r',
        expiresAt: DateTime.utc(2030),
      ),
    );

/// A request as the connector hands it out, with what it fills in.
Map<String, Object?> _request(
  String id, {
  String title = 'Dentist',
  bool allDay = false,
  String start = '2026-12-19T10:00',
  String end = '2026-12-19T10:30',
  String? timeZone,
  int? reminderMinutes,
  String showAs = 'busy',
  String? location,
  String? notes,
}) =>
    {
      'id': id,
      'title': title,
      'allDay': allDay,
      'start': start,
      'end': end,
      'timeZone': timeZone,
      'reminderMinutes': reminderMinutes ?? (allDay ? 1080 : 15),
      'showAs': showAs,
      'location': location,
      'notes': notes,
    };

/// A request's id, as the connector makes them: 32 lowercase hex digits.
String _id(int n) => n.toRadixString(16).padLeft(32, '0');

DuetMeetingRequest _read(Map<String, Object?> json) =>
    DuetMeetingRequest.fromJson(json)!;

const _key = 'KEY1-KEY2-KEY3-KEY4-KEY5-KEY6';

/// MyEmail's half of Duet adding meetings: what it takes from the
/// connector, what it makes of each, what it reports, and what it says.
void main() {
  group('the settings', () {
    test('an old record, from before meetings, reads as off', () {
      // As 3.25.4 wrote it.
      const old = '{"enabled":true,"server":"https://example.test",'
          '"accounts":["a"],"readOnce":[]}';
      final read = DuetSettings.fromJson(old);
      expect(read.enabled, isTrue);
      expect(read.meetingsAccountId, isNull);
      const on = DuetSettings(enabled: true, meetingsAccountId: 'h');
      expect(DuetSettings.fromJson(on.toJson()), on);
      expect(on.copyWith(meetingsAccountId: null).meetingsAccountId, isNull);
      expect(on.copyWith(enabled: false).meetingsAccountId, 'h');
      expect(on, isNot(const DuetSettings(enabled: true)));
    });

    test('an account removed takes no more meetings', () async {
      final engine = SampleMailEngine();
      final hadco = await _hadcoOn(engine);
      final ui = MemoryUiStateStore();
      await ui.writeString(
        UiStateKeys.duet,
        DuetSettings(enabled: true, meetingsAccountId: hadco.id).toJson(),
      );
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        mailEngineProvider.overrideWithValue(engine),
      ]);
      addTearDown(c.dispose);
      await c.read(accountsProvider.future);
      expect(c.read(duetSettingsProvider).meetingsAccountId, hadco.id);

      await c.read(accountsProvider.notifier).remove(hadco.id);
      expect(c.read(duetSettingsProvider).meetingsAccountId, isNull);
      expect(
        DuetSettings.fromJson(ui.readString(UiStateKeys.duet)).meetingsAccountId,
        isNull,
        reason: 'kept where the background reads it',
      );
    });
  });

  group('the drafts', () {
    test('timed: on the phone\'s zone where none is named, or the one '
        'named', () {
      final own = duetMeetingDraft(
        _read(_request(_id(1))),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      );
      expect(own.accountId, 'h');
      expect(own.calendarId, CalendarEvent.mainCalendar);
      expect(own.title, 'Dentist');
      expect(own.allDay, isFalse);
      expect(own.start, DateTime(2026, 12, 19, 10));
      expect(own.end, DateTime(2026, 12, 19, 10, 30));
      expect(own.timeZone, 'Asia/Jerusalem');

      final named = duetMeetingDraft(
        _read(_request(_id(2), timeZone: 'America/New_York')),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      );
      expect(named.start, DateTime(2026, 12, 19, 10),
          reason: "the figures on New York's clock");
      expect(named.timeZone, 'America/New_York');

      // The phone would not say: the figures are its own, and go as UTC.
      final unknown =
          duetMeetingDraft(_read(_request(_id(3))), accountId: 'h');
      expect(unknown.timeZone, isNull);
      expect(unknown.asSent.timeZone, 'UTC');

      // An empty name is none.
      expect(
          duetMeetingDraft(_read(_request(_id(4), timeZone: ' ')),
                  accountId: 'h', deviceZone: 'Asia/Jerusalem')
              .timeZone,
          'Asia/Jerusalem');
    });

    test('an old name of a zone is its modern one', () {
      String? zoneOf(String name) => duetMeetingDraft(
            _read(_request(_id(1), timeZone: name)),
            accountId: 'h',
          ).timeZone;
      expect(zoneOf('Asia/Calcutta'), 'Asia/Kolkata');
      expect(zoneOf('US/Eastern'), 'America/New_York');
      expect(zoneOf('Israel'), 'Asia/Jerusalem');
      expect(zoneOf('Etc/UTC'), 'UTC');
      expect(zoneOf('GMT'), 'UTC');
      expect(zoneOf('UTC'), 'UTC');
      // Every modern name in the table is one the phone knows.
      for (final MapEntry(:key, :value) in oldZoneNames.entries) {
        expect(knownZone(key), value, reason: key);
      }
      expect(knownZone('Mars/Olympus_Mons'), isNull);
    });

    test('all day: the last day is the draft\'s end, and the day after it '
        'goes to Graph', () {
      final one = duetMeetingDraft(
        _read(_request(_id(1),
            allDay: true, start: '2026-12-19', end: '2026-12-19')),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      );
      expect(one.allDay, isTrue);
      expect(one.start, DateTime(2026, 12, 19));
      expect(one.end, DateTime(2026, 12, 19));
      expect(one.timeZone, 'Asia/Jerusalem');
      final wire = GraphCalendarApi.eventJson(one);
      expect(wire['isAllDay'], isTrue);
      expect(wire['start'],
          {'dateTime': '2026-12-19T00:00:00', 'timeZone': 'Asia/Jerusalem'});
      expect(wire['end'],
          {'dateTime': '2026-12-20T00:00:00', 'timeZone': 'Asia/Jerusalem'});

      // On the phone's clock, whatever zone was named, as New meeting
      // has a whole day: one in another zone shows in Outlook as hours
      // across two days.
      final three = duetMeetingDraft(
        _read(_request(_id(2),
            allDay: true,
            start: '2026-12-19',
            end: '2026-12-21',
            timeZone: 'America/New_York')),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      );
      expect(three.end, DateTime(2026, 12, 21));
      expect(three.timeZone, 'Asia/Jerusalem');
      expect(GraphCalendarApi.eventJson(three)['end'],
          {'dateTime': '2026-12-22T00:00:00', 'timeZone': 'Asia/Jerusalem'});
      // A zone not known is not read for one either.
      expect(
          duetMeetingDraft(
            _read(_request(_id(3),
                allDay: true,
                start: '2026-12-19',
                end: '2026-12-19',
                timeZone: 'Mars/Olympus_Mons')),
            accountId: 'h',
            deviceZone: 'Asia/Jerusalem',
          ).timeZone,
          'Asia/Jerusalem');

      // With the phone's zone not known, a whole day waits.
      expect(
          () => duetMeetingDraft(
                _read(_request(_id(4),
                    allDay: true, start: '2026-12-19', end: '2026-12-19')),
                accountId: 'h',
              ),
          throwsA(isA<DuetMeetingNotYet>()));
    });

    test('the reminder and how it shows', () {
      MeetingDraft draft(Map<String, Object?> json) =>
          duetMeetingDraft(_read(json),
              accountId: 'h', deviceZone: 'Asia/Jerusalem');
      final timed = draft(_request(_id(1), reminderMinutes: 30, showAs: 'oof'));
      expect(timed.reminder, const Reminder.before(30));
      expect(timed.showAs, EventShowAs.outOfOffice);
      final wire = GraphCalendarApi.eventJson(timed);
      expect(wire['isReminderOn'], isTrue);
      expect(wire['reminderMinutesBeforeStart'], 30);
      expect(wire['showAs'], 'oof');

      final day = draft(_request(_id(2),
          allDay: true,
          start: '2026-12-19',
          end: '2026-12-19',
          showAs: 'free'));
      expect(day.reminder, const Reminder.before(1080));
      expect(GraphCalendarApi.eventJson(day)['showAs'], 'free');

      expect(draft(_request(_id(3), reminderMinutes: 0)).reminder,
          const Reminder.before(0));
      expect(draft(_request(_id(4), showAs: 'tentative')).showAs,
          EventShowAs.tentative);
      expect(draft(_request(_id(5), showAs: 'workingElsewhere')).showAs,
          EventShowAs.workingElsewhere);
      expect(draft(_request(_id(6), showAs: 'sideways')).showAs,
          EventShowAs.busy);
      // Left out, as the connector never does: Outlook's own.
      final bare = _request(_id(7))..remove('reminderMinutes');
      expect(draft(bare).reminder, const Reminder.before(15));
    });

    test('the place, and the notes with the closing line', () {
      final full = duetMeetingDraft(
        _read(_request(_id(1),
            location: ' Room 4 ', notes: 'Bring the drawings.\n')),
        accountId: 'h',
      );
      expect(full.location, 'Room 4');
      expect(full.notes,
          'Bring the drawings.\n\nAdded by Claude (Duet) through MyEmail.');
      final none = duetMeetingDraft(_read(_request(_id(2))), accountId: 'h');
      expect(none.location, '');
      expect(none.notes, DuetMeetings.closingLine);
    });

    test('nobody on it and not online, ever; the request id as the '
        'transaction id', () {
      final requests = [
        _request(_id(0xaaaa)),
        _request(_id(0xbbbb), timeZone: 'Europe/London'),
        _request(_id(0xcccc),
            allDay: true, start: '2026-12-19', end: '2026-12-20'),
        // Fields it never has are not read: nobody is asked.
        {
          ..._request(_id(0xdddd)),
          'attendees': ['someone@example.com'],
          'online': true,
        },
      ];
      for (final json in requests) {
        final draft = duetMeetingDraft(_read(json),
            accountId: 'h', deviceZone: 'Asia/Jerusalem');
        expect(draft.attendees, isEmpty);
        expect(draft.hasAttendees, isFalse);
        expect(draft.online, isNull);
        expect(draft.prepared, isNull);
        expect(draft.recurrence, isNull);
        expect(draft.transactionId, json['id']);
        final wire = GraphCalendarApi.eventJson(draft);
        expect(wire['attendees'], isEmpty);
        expect(wire['isOnlineMeeting'], isFalse);
        expect(wire.containsKey('onlineMeetingProvider'), isFalse);
      }
    });

    test('Graph is sent the request id as its transaction id', () async {
      final sent = <http.Request>[];
      final api = GraphCalendarApi(
        accessToken: ({bool force = false}) async => 'token',
        httpClient: MockClient((r) async {
          sent.add(r);
          return http.Response(jsonEncode({'id': 'event-1'}), 201);
        }),
      );
      await api.createEvent(duetMeetingDraft(
        _read(_request(_id(0xaaaa))),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      ));
      final body = jsonDecode(sent.single.body) as Map;
      expect(body['transactionId'], _id(0xaaaa));
      expect(body['attendees'], isEmpty);
      expect(body['isOnlineMeeting'], isFalse);
      expect(body['start'],
          {'dateTime': '2026-12-19T10:00:00', 'timeZone': 'Asia/Jerusalem'});
    });

    test("Google is given an id it takes, the same for the same request",
        () {
      // Duet's ids, and New meeting's own keys, go as they are.
      expect(GoogleCalendarApi.eventIdFor(_id(1)), _id(1));
      final made = MeetingDraft.newTransactionId();
      expect(GoogleCalendarApi.eventIdFor(made), made);
      // Any other is written as the hex of its bytes, the same each time.
      final other = GoogleCalendarApi.eventIdFor('dm_AAAA');
      expect(other, matches(RegExp(r'^[a-v0-9]{5,1024}$')));
      expect(GoogleCalendarApi.eventIdFor('dm_AAAA'), other);
      expect(GoogleCalendarApi.eventIdFor('dm_BBBB'), isNot(other));
    });

    test('what cannot be read is refused, in plain words', () {
      String why(Map<String, Object?> json) {
        try {
          duetMeetingDraft(_read(json), accountId: 'h');
          return 'made';
        } on DuetMeetingRefused catch (e) {
          return e.reason;
        }
      }

      expect(why(_request(_id(1), title: '  ')), 'It had no title.');
      expect(why(_request(_id(2), start: '2026-02-30T10:00')),
          'Its start or end could not be read.');
      expect(why(_request(_id(3), end: 'tomorrow')),
          'Its start or end could not be read.');
      expect(why(_request(_id(4), end: '2026-12-19T09:00')),
          'It ends before it starts.');
      expect(
          why(_request(_id(5),
              allDay: true, start: '2026-12-19', end: '2026-12-18')),
          'It ends before it starts.');
      expect(why(_request(_id(6), timeZone: 'Mars/Olympus_Mons')),
          "Its time zone isn't one MyEmail knows.");
      expect(why(_request(_id(7), timeZone: 'UTC')), 'made');
      expect(DuetMeetingRequest.fromJson({'title': 'no id'}), isNull);
    });

    test('when, in the phone\'s words', () {
      MeetingDraft draft(Map<String, Object?> json) =>
          duetMeetingDraft(_read(json),
              accountId: 'h', deviceZone: 'Asia/Jerusalem');
      expect(whenOf(draft(_request(_id(1))), use24h: true),
          'Sat 19 Dec 2026, 10:00–10:30');
      expect(whenOf(draft(_request(_id(2))), use24h: false),
          'Sat 19 Dec 2026, 10:00 AM–10:30 AM');
      expect(
          whenOf(
              draft(_request(_id(3),
                  start: '2026-12-19T22:00', end: '2026-12-20T01:00')),
              use24h: true),
          'Sat 19 Dec 2026, 22:00 – Sun 20 Dec 2026, 01:00');
      expect(
          whenOf(draft(_request(_id(4), timeZone: 'America/New_York')),
              named: 'America/New_York', use24h: true),
          'Sat 19 Dec 2026, 10:00–10:30 (America/New_York)');
      expect(
          whenOf(
              draft(_request(_id(5),
                  allDay: true, start: '2026-12-19', end: '2026-12-19')),
              use24h: true),
          'Sat 19 Dec 2026, all day');
      expect(
          whenOf(
              draft(_request(_id(6),
                  allDay: true, start: '2026-12-19', end: '2026-12-21')),
              use24h: true),
          'Sat 19 Dec 2026 – Mon 21 Dec 2026, all day');
    });

    test('which failures are for good, and which pass', () {
      // For good: reported, with words of the phone's own.
      expect(
          DuetMeetings.reasonFor(const CalendarNotTaken(
              'Microsoft refused the meeting (ErrorInvalidRequest): '
              'what the server said')),
          'The calendar refused it.');
      expect(DuetMeetings.reasonFor(const CalendarRefused('no')),
          'The calendar refused it.');
      expect(DuetMeetings.reasonFor(const CalendarUnavailable('none')),
          "That account's calendar can't take meetings from MyEmail.");
      expect(DuetMeetings.reasonFor(ArgumentError('bad')),
          'It could not be made into a meeting.');
      // Passing: no connection, a server in trouble, a throttle, a sign-in.
      expect(
          DuetMeetings.reasonFor(
              const ConnectionFailed('Could not reach Microsoft.')),
          isNull);
      expect(
          DuetMeetings.reasonFor(const ConnectionFailed(
              'Microsoft is having trouble (HTTP 503). Try again shortly.')),
          isNull);
      expect(
          DuetMeetings.reasonFor(
              const CalendarNotTaken('slow down', throttled: true)),
          isNull);
      expect(
          DuetMeetings.reasonFor(const AuthenticationFailed('sign in')),
          isNull);
      expect(DuetMeetings.reasonFor(const SignInNeedsConsent('consent')),
          isNull);
      expect(DuetMeetings.reasonFor(StateError('?')), isNull);
    });
  });

  group('a pass', () {
    late _Calendar engine;
    late Account hadco;
    late MemoryUiStateStore ui;
    late MemoryCredentialStore secrets;
    late FakeMailNotifier notifier;
    late List<http.Request> sent;
    late List<Map<String, Object?>> waiting;
    late int takeStatus;
    late DateTime now;
    late String here;

    MockClient connector() => MockClient((request) async {
          sent.add(request);
          final body = jsonDecode(request.body) as Map;
          if (body['action'] == 'take') {
            if (takeStatus != 200) {
              return http.Response('{"error":"busy"}', takeStatus);
            }
            final out = [...waiting];
            waiting.clear();
            return http.Response(jsonEncode({'requests': out}), 200);
          }
          return http.Response(jsonEncode({'ok': true, 'unknown': []}), 200);
        });

    DuetMeetings meetings() => DuetMeetings(
          engine: engine,
          ui: ui,
          secrets: secrets,
          notifier: notifier,
          client: connector(),
          clock: () => now,
        );

    List<Map<String, Object?>> bodies(String action) => [
          for (final r in sent)
            if ((jsonDecode(r.body) as Map)['action'] == action)
              (jsonDecode(r.body) as Map).cast<String, Object?>(),
        ];

    List<Map<String, Object?>> reported() => [
          for (final b in bodies('report'))
            for (final r in b['results'] as List)
              (r as Map).cast<String, Object?>(),
        ];

    Future<void> switchOn({String? accountId}) async {
      await ui.writeString(
        UiStateKeys.duet,
        DuetSettings(
          enabled: true,
          server: 'https://connector.example/',
          meetingsAccountId: accountId ?? hadco.id,
        ).toJson(),
      );
      await secrets.writeSecret(DuetUploader.keyName, _key);
    }

    setUp(() async {
      engine = _Calendar();
      hadco = await _hadcoOn(engine);
      ui = MemoryUiStateStore();
      secrets = MemoryCredentialStore();
      notifier = FakeMailNotifier();
      sent = [];
      waiting = [];
      takeStatus = 200;
      now = DateTime(2026, 12, 13, 9);
      // The phone's zone as the app kept it: one on this machine's clock,
      // so what a test says of the local day holds wherever it runs.
      here = allTimeZones()
          .firstWhere((z) => DuetMeetings.zoneHasOffsetNow(z, now));
      await ui.writeString(UiStateKeys.deviceZone, here);
    });

    test('off unless every condition holds', () async {
      Future<bool> ran() async {
        final result = await meetings().run(force: true);
        return result.ran;
      }

      expect(await ran(), isFalse, reason: 'nothing set');
      await switchOn();
      await ui.writeString(
        UiStateKeys.duet,
        DuetSettings(enabled: false, meetingsAccountId: hadco.id).toJson(),
      );
      expect(await ran(), isFalse, reason: 'switched off');
      await ui.writeString(
        UiStateKeys.duet,
        const DuetSettings(enabled: true).toJson(),
      );
      expect(await ran(), isFalse, reason: 'no calendar named');
      await switchOn(accountId: 'acct-gone');
      expect(await ran(), isFalse, reason: 'an account no longer here');
      await switchOn(accountId: 'acct-personal');
      expect(await ran(), isFalse,
          reason: 'an app password reaches no calendar');
      await switchOn();
      await secrets.deleteSecret(DuetUploader.keyName);
      expect(await ran(), isFalse, reason: 'no key');
      expect(sent, isEmpty);

      await switchOn();
      expect(await ran(), isTrue);
      expect(bodies('take'), hasLength(1));
    });

    test('the take and the report', () async {
      await switchOn();
      waiting.addAll([
        _request(_id(0xaaaa)),
        _request(_id(0xbbbb),
            title: 'Holiday',
            allDay: true,
            start: '2026-12-24',
            end: '2026-12-26'),
      ]);
      final result = await meetings().run();
      expect(result.ran, isTrue);
      expect(result.took, 2);
      expect(result.added, 2);
      expect(result.accountId, hadco.id);

      final take = sent.first;
      expect(take.method, 'POST');
      expect(take.url.toString(), 'https://connector.example/api/meetings');
      expect(take.headers['X-MyEmail-Upload-Key'], _key);
      expect(take.headers['Content-Type'], startsWith('application/json'));
      final device = ui.readString(UiStateKeys.duetDevice);
      expect(device, isNotNull);
      expect(device!.length, inInclusiveRange(16, 64));
      expect(bodies('take').single, {'action': 'take', 'device': device});

      expect(bodies('report'), hasLength(1));
      final report = bodies('report').single;
      expect(report['action'], 'report');
      expect(report['device'], device);
      expect(report['results'], [
        {
          'id': _id(0xaaaa),
          'state': 'added',
          'when': 'Sat 19 Dec 2026, 10:00–10:30',
        },
        {
          'id': _id(0xbbbb),
          'state': 'added',
          'when': 'Thu 24 Dec 2026 – Sat 26 Dec 2026, all day',
        },
      ]);
      expect(sent.last.headers['X-MyEmail-Upload-Key'], _key);

      // The same name next time.
      now = now.add(const Duration(minutes: 6));
      await meetings().run();
      expect(bodies('take').last['device'], device);
      expect(bodies('report'), hasLength(1), reason: 'nothing more to say');
    });

    test('each added through the engine, as the drafts say', () async {
      await switchOn();
      waiting.add(_request(_id(0xaaaa),
          notes: 'Bring the drawings.', location: 'Room 4'));
      await meetings().run(zone: 'Asia/Jerusalem');
      final made = engine.meetings.single;
      expect(made.accountId, hadco.id);
      expect(made.title, 'Dentist');
      expect(made.timeZone, 'Asia/Jerusalem');
      expect(made.transactionId, _id(0xaaaa));
      expect(made.attendees, isEmpty);
      expect(made.online, isNull);
      expect(made.location, 'Room 4');
      expect(made.notes, endsWith('\n\n${DuetMeetings.closingLine}'));
      expect(ui.readString(UiStateKeys.deviceZone), 'Asia/Jerusalem',
          reason: 'kept for the background');
    });

    test('the background uses the zone the app kept, while it is still '
        "the phone's", () async {
      await switchOn();
      final elsewhere = allTimeZones()
          .firstWhere((z) => !DuetMeetings.zoneHasOffsetNow(z, now));

      waiting.add(_request(_id(1)));
      await meetings().run();
      expect(engine.meetings.last.timeZone, here);

      await ui.writeString(UiStateKeys.deviceZone, elsewhere);
      waiting.addAll([
        _request(_id(2)),
        _request(_id(3),
            title: 'Holiday', allDay: true, start: '2026-12-24',
            end: '2026-12-24'),
      ]);
      now = now.add(const Duration(minutes: 6));
      final moved = await meetings().run();
      expect(engine.meetings.last.timeZone, isNull,
          reason: 'the phone has moved since: its own times, sent as UTC');
      // A whole day waits for the zone: not reported, nothing said.
      expect(moved.added, 1);
      expect(moved.left, 1);
      expect(reported().map((r) => r['id']), [_id(1), _id(2)]);
      expect(notifier.notices.map((n) => n.title),
          [DuetMeetings.addedTitle, DuetMeetings.addedTitle]);

      // The app in front knows it.
      waiting.add(_request(_id(3),
          title: 'Holiday', allDay: true, start: '2026-12-24',
          end: '2026-12-24'));
      now = now.add(const Duration(minutes: 6));
      expect((await meetings().run(zone: here)).added, 1);
      expect(engine.meetings.last.title, 'Holiday');
      expect(engine.meetings.last.timeZone, here);

      // And none kept at all, as on a phone the app has not run on since.
      await ui.writeString(UiStateKeys.deviceZone, null);
      waiting.add(_request(_id(4),
          allDay: true, start: '2026-12-25', end: '2026-12-25'));
      now = now.add(const Duration(minutes: 6));
      expect((await meetings().run()).left, 1);
    });

    test('an end already past: failed, and no event', () async {
      await switchOn();
      waiting.addAll([
        _request(_id(1), start: '2026-12-12T10:00', end: '2026-12-12T10:30'),
        _request(_id(2),
            title: 'Yesterday',
            allDay: true,
            start: '2026-12-12',
            end: '2026-12-12'),
        _request(_id(3),
            title: 'Today', allDay: true, start: '2026-12-13', end: '2026-12-13'),
      ]);
      final result = await meetings().run();
      expect(result.failed, 2);
      expect(result.added, 1);
      expect(engine.meetings.map((m) => m.title), ['Today']);
      expect(reported().where((r) => r['state'] == 'failed'), [
        {'id': _id(1), 'state': 'failed', 'reason': DuetMeetings.timePassed},
        {'id': _id(2), 'state': 'failed', 'reason': DuetMeetings.timePassed},
      ]);
    });

    test('an end past on the clock of the zone it names', () async {
      await switchOn();
      // 10:30 in New York is 15:30 UTC that day.
      now = DateTime.utc(2026, 12, 19, 15).toLocal();
      waiting.add(_request(_id(1), timeZone: 'America/New_York'));
      expect((await meetings().run()).added, 1);

      now = DateTime.utc(2026, 12, 19, 16).toLocal();
      waiting.add(_request(_id(2), timeZone: 'America/New_York'));
      expect((await meetings().run()).failed, 1);
      expect(engine.meetings, hasLength(1));
    });

    test('a failure for good is reported, one that passes is not, all in '
        'one call', () async {
      await switchOn();
      engine.failing['Refused'] = const CalendarNotTaken(
          'Microsoft refused the meeting (ErrorInvalidRequest): the '
          "server's own words");
      engine.failing['Offline'] =
          const ConnectionFailed('Could not reach Microsoft.');
      engine.failing['Throttled'] =
          const CalendarNotTaken('slow down', throttled: true);
      engine.failing['Sign in'] = const SignInNeedsConsent('consent');
      engine.failing['Trouble'] = const ConnectionFailed(
          'Microsoft is having trouble (HTTP 502). Try again shortly.');
      waiting.addAll([
        _request(_id(1), title: 'Refused'),
        _request(_id(2), title: 'Offline'),
        _request(_id(3), title: 'Throttled'),
        _request(_id(4), title: 'Fine'),
        _request(_id(5), title: 'Sign in'),
        _request(_id(6), title: 'Trouble'),
      ]);
      final result = await meetings().run();
      expect(result.took, 6);
      expect(result.added, 1);
      expect(result.failed, 1);
      expect(result.left, 4);
      expect(bodies('report'), hasLength(1));
      expect(reported(), [
        {'id': _id(1), 'state': 'failed', 'reason': 'The calendar refused it.'},
        {
          'id': _id(4),
          'state': 'added',
          'when': 'Sat 19 Dec 2026, 10:00–10:30',
        },
      ]);
      expect(jsonEncode(reported()), isNot(contains('own words')),
          reason: "never the server's text");
      expect(notifier.notices.map((n) => n.title), [
        DuetMeetings.failedTitle,
        DuetMeetings.addedTitle,
        DuetMeetings.waitingTitle,
      ], reason: 'nothing said of those tried again but the sign-in');
    });

    test('a sign-in to redo: not reported, and Ron told once for each '
        'request', () async {
      await switchOn();
      // One told of three days ago: long gone from the connector.
      await ui.writeString(
        UiStateKeys.duetMeetingsTold,
        jsonEncode({
          _id(9): now.subtract(const Duration(days: 3)).toIso8601String(),
        }),
      );
      engine.failing['Dentist'] = const SignInNeedsConsent('consent');
      // Graph's 403, an administrator's consent missing.
      engine.failing['Review'] = const AuthenticationFailed(
          "Microsoft would not let the app use this account's calendar.");
      waiting.addAll([_request(_id(1)), _request(_id(2), title: 'Review')]);
      final first = await meetings().run();
      expect(first.left, 2);
      expect(bodies('report'), isEmpty);
      expect(notifier.notices.map((n) => (n.id, n.title, n.body, n.payload)), [
        (
          DuetMeetings.noticeId(_id(1)),
          "Duet's meeting is waiting",
          'Hadco needs Sign in again',
          passwordPayload(hadco.id),
        ),
        (
          DuetMeetings.noticeId(_id(2)),
          "Duet's meeting is waiting",
          'Hadco needs Sign in again',
          passwordPayload(hadco.id),
        ),
      ]);
      final told = (jsonDecode(ui.readString(UiStateKeys.duetMeetingsTold)!)
              as Map)
          .keys;
      expect(told, unorderedEquals([_id(1), _id(2)]),
          reason: 'the old one pruned');

      // Handed out again once the lease is up, and still waiting: not said
      // again.
      now = now.add(const Duration(minutes: 11));
      waiting.addAll([_request(_id(1)), _request(_id(2), title: 'Review')]);
      expect((await meetings().run()).left, 2);
      expect(notifier.notices, hasLength(2));

      // Signed in again: added, and that word takes the waiting one's place.
      engine.failing.clear();
      now = now.add(const Duration(minutes: 11));
      waiting.add(_request(_id(1)));
      expect((await meetings().run()).added, 1);
      expect(notifier.notices.last.title, DuetMeetings.addedTitle);
      expect(notifier.notices.last.id, notifier.notices.first.id);
    });

    test('only what passes: no report at all', () async {
      await switchOn();
      engine.failing['Dentist'] =
          const ConnectionFailed('Could not reach Microsoft.');
      waiting.add(_request(_id(1)));
      final result = await meetings().run();
      expect(result.left, 1);
      expect(bodies('report'), isEmpty);
      expect(notifier.notices, isEmpty);
    });

    test('what cannot be read is reported failed; one with no id is '
        'left', () async {
      await switchOn();
      waiting.addAll([
        _request(_id(1), start: '2026-02-30T10:00'),
        {'title': 'no id'},
      ]);
      final result = await meetings().run();
      expect(result.took, 1);
      expect(reported(), [
        {
          'id': _id(1),
          'state': 'failed',
          'reason': 'Its start or end could not be read.',
        },
      ]);
      expect(engine.meetings, isEmpty);
    });

    test('the connector answering otherwise: nothing taken or said',
        () async {
      await switchOn();
      takeStatus = 503;
      waiting.add(_request(_id(1)));
      final result = await meetings().run();
      expect(result.ran, isTrue);
      expect(result.took, 0);
      expect(bodies('report'), isEmpty);
      expect(engine.meetings, isEmpty);
    });

    test('every five minutes at most', () async {
      await switchOn();
      expect((await meetings().run()).ran, isTrue);
      now = now.add(const Duration(minutes: 4, seconds: 59));
      expect((await meetings().run()).ran, isFalse);
      expect(bodies('take'), hasLength(1));
      expect((await meetings().run(force: true)).ran, isTrue);
      now = now.add(const Duration(minutes: 5, seconds: 1));
      expect((await meetings().run()).ran, isTrue);
      // The clock put back: not held for good.
      now = now.subtract(const Duration(hours: 1));
      expect((await meetings().run()).ran, isTrue);
      expect(bodies('take'), hasLength(4));
    });

    test('what Ron is told', () async {
      await switchOn();
      engine.failing['Refused'] = const CalendarRefused('no');
      waiting.addAll([
        _request(_id(1)),
        _request(_id(2), title: 'Refused', start: '2026-12-20T09:00',
            end: '2026-12-20T09:30'),
        _request(_id(3),
            title: 'Gone', start: '2026-12-01T09:00', end: '2026-12-01T09:30'),
        _request(_id(4), title: 'New York', timeZone: 'America/New_York'),
      ]);
      await ui.writeString(UiStateKeys.clock24h, 'false');
      await meetings().run();
      final notices = notifier.notices;
      expect(notices.map((n) => (n.title, n.body)), [
        (DuetMeetings.addedTitle, 'Dentist · Sat 19 Dec 2026, 10:00 AM–10:30 AM'),
        (DuetMeetings.failedTitle, 'Refused: The calendar refused it.'),
        (DuetMeetings.failedTitle,
            'Gone: Its time had passed when MyEmail got it.'),
        (DuetMeetings.addedTitle,
            'New York · Sat 19 Dec 2026, 10:00 AM–10:30 AM (America/New_York)'),
      ]);
      expect(DuetMeetings.addedTitle, 'Duet added a meeting');
      expect(DuetMeetings.failedTitle, "Duet's meeting wasn't added");
      // A tap opens the calendar on the meeting's day.
      expect(notices[0].payload, calendarDayPayload(DateTime(2026, 12, 19)));
      expect(notices[1].payload, calendarDayPayload(DateTime(2026, 12, 20)));
      expect(notices[2].payload, calendarDayPayload(DateTime(2026, 12, 1)));
      expect(notices[0].colour, hadco.colorValue);
      expect(notices.map((n) => n.id).toSet(), hasLength(4));
      expect(notices[0].id, DuetMeetings.noticeId(_id(1)));
    });

    test('the calendar read again after a meeting is added, and only then',
        () async {
      await switchOn();
      final readAgain = <String>[];
      Future<void> pass() => takeDuetMeetingsIfDue(
            engine,
            ui,
            secrets,
            notifier,
            client: connector(),
            clock: () => now,
            afterAdding: (id) async => readAgain.add(id),
          );

      await pass();
      expect(readAgain, isEmpty, reason: 'nothing added');

      now = now.add(const Duration(minutes: 6));
      waiting.addAll([_request(_id(1)), _request(_id(2), title: 'Lunch')]);
      await pass();
      expect(readAgain, [hadco.id], reason: 'once, for the account');
    });

    test("in the background: the account's calendar read again, and the "
        'app told', () async {
      final app = ReceivePort();
      IsolateNameServer.removePortNameMapping(calendarReadAgainPortName);
      IsolateNameServer.registerPortWithName(
          app.sendPort, calendarReadAgainPortName);
      addTearDown(() {
        IsolateNameServer.removePortNameMapping(calendarReadAgainPortName);
        app.close();
      });
      final heard = <Object?>[];
      app.listen(heard.add);

      await readCalendarAfterDuet(
        engine,
        ui,
        notifier,
        hadco.id,
        surface: FakeHomeScreenSurface(),
        links: const NoInternetCalendars(),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(engine.read, contains(hadco.id));
      expect(heard, [
        [hadco.id],
      ]);
    });
  });

  group('Settings, Claude (Duet)', () {
    testWidgets('Meetings from Duet: off until switched on with a key, then '
        'the calendars MyEmail writes to', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      final hadco = (await tester.runAsync(() => _hadcoOn(engine)))!;
      final ui = MemoryUiStateStore();
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
        mailEngineProvider.overrideWithValue(engine),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();

      final picker = find.byKey(const ValueKey('duet-meetings-account'));
      await tester.ensureVisible(picker);
      expect(find.text('Meetings from Duet'), findsOneWidget);
      expect(find.text('Duet may add meetings to'), findsOneWidget);
      expect(
          find.text('Only on this calendar, with nobody invited. Each one is '
              "added at the next check, and you're told."),
          findsOneWidget);
      expect(find.byKey(const ValueKey('duet-meetings-off')), findsOneWidget);
      expect(tester.widget<DropdownButton<String>>(picker).onChanged, isNull,
          reason: 'off until switched on with a key');

      await tester.tap(find.byKey(const ValueKey('duet-on')));
      await tester.pumpAndSettle();
      expect(tester.widget<DropdownButton<String>>(picker).onChanged, isNull,
          reason: 'no key yet');
      await tester.enterText(
          find.byKey(const ValueKey('duet-key')), 'abcd-efgh-jkmn-pqrs-tuvw-xyz2');
      await tester.pumpAndSettle();
      expect(tester.widget<DropdownButton<String>>(picker).onChanged, isNotNull);
      expect(find.byKey(const ValueKey('duet-meetings-off')), findsNothing);

      // None, and the accounts whose calendar MyEmail writes: not the two
      // with app passwords.
      final items = tester.widget<DropdownButton<String>>(picker).items!;
      expect(items.map((i) => i.value), ['', hadco.id]);

      await tester.ensureVisible(picker);
      await tester.tap(picker);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hadco').last);
      await tester.pumpAndSettle();
      expect(c.read(duetSettingsProvider).meetingsAccountId, hadco.id);
      expect(
          DuetSettings.fromJson(ui.readString(UiStateKeys.duet))
              .meetingsAccountId,
          hadco.id,
          reason: 'kept where the background reads it');

      await tester.tap(picker);
      await tester.pumpAndSettle();
      await tester.tap(find.text('None').last);
      await tester.pumpAndSettle();
      expect(c.read(duetSettingsProvider).meetingsAccountId, isNull);
    });
  });
}

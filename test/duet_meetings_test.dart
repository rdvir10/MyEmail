import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
import 'package:myemail/domain/error_report.dart' show NeedsSignIn;
import 'package:myemail/domain/password_expiry.dart' show passwordPayload;
import 'package:myemail/domain/time_zones.dart'
    show allTimeZones, ianaZoneOf, isTimeZone;
import 'package:myemail/state/duet_providers.dart';
import 'package:myemail/state/providers.dart';
import 'package:myemail/state/sync_providers.dart' show mailNotifierProvider;
import 'package:myemail/ui/settings/duet_screen.dart';
import 'package:myemail/ui/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

/// The sample engine, with meetings that fail as a test says: by title;
/// what happens as each is made; and the calendars it was asked to read,
/// by account.
class _Calendar extends SampleMailEngine {
  final Map<String, Object> failing = {};
  final List<String> read = [];
  void Function()? onCreate;

  @override
  Future<CreatedMeeting> createMeeting(MeetingDraft meeting) async {
    onCreate?.call();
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
  DateTime? made,
}) =>
    {
      'id': id,
      'made': ?made?.millisecondsSinceEpoch,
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

/// A notice as the fake notifier keeps it.
typedef _Notice = ({
  int id,
  String title,
  String body,
  String payload,
  int? colour,
});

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
    test("timed: on the phone's clock where it names no zone or the "
        "phone's own; the instants, in UTC, where it names another", () {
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

      // The phone's own named: as New meeting sends it.
      final same = duetMeetingDraft(
        _read(_request(_id(2), timeZone: 'Asia/Jerusalem')),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      );
      expect(same.start, DateTime(2026, 12, 19, 10));
      expect(same.timeZone, 'Asia/Jerusalem');

      // Another: 10:00 in New York is 15:00 UTC that day. Graph's list of
      // zone names lacks many; every calendar takes UTC.
      final named = duetMeetingDraft(
        _read(_request(_id(3), timeZone: 'America/New_York')),
        accountId: 'h',
        deviceZone: 'Asia/Jerusalem',
      );
      expect(named.start, DateTime.utc(2026, 12, 19, 15));
      expect(named.end, DateTime.utc(2026, 12, 19, 15, 30));
      expect(named.timeZone, 'UTC');
      const wire = {'dateTime': '2026-12-19T15:00:00', 'timeZone': 'UTC'};
      expect(GraphCalendarApi.eventJson(named)['start'], wire);
      expect(GoogleCalendarApi.eventJson(named)['start'], wire);
      for (final (zone, utc) in [
        ('Europe/Rome', DateTime.utc(2026, 12, 19, 9)),
        ('Asia/Ho_Chi_Minh', DateTime.utc(2026, 12, 19, 3)),
        ('America/Toronto', DateTime.utc(2026, 12, 19, 15)),
      ]) {
        final there = duetMeetingDraft(
          _read(_request(_id(4), timeZone: zone)),
          accountId: 'h',
          deviceZone: 'Asia/Jerusalem',
        );
        expect((there.start, there.timeZone), (utc, 'UTC'), reason: zone);
      }
      // The phone's zone not known: the same.
      expect(
          duetMeetingDraft(
            _read(_request(_id(5), timeZone: 'America/New_York')),
            accountId: 'h',
          ).start,
          DateTime.utc(2026, 12, 19, 15));

      // The phone would not say: the figures are its own, and go as UTC.
      final unknown =
          duetMeetingDraft(_read(_request(_id(6))), accountId: 'h');
      expect(unknown.timeZone, isNull);
      expect(unknown.asSent.timeZone, 'UTC');

      // An empty name is none.
      expect(
          duetMeetingDraft(_read(_request(_id(7), timeZone: ' ')),
                  accountId: 'h', deviceZone: 'Asia/Jerusalem')
              .timeZone,
          'Asia/Jerusalem');
    });

    test('with no zone named or known, Graph is sent the instant in UTC',
        () async {
      final sent = <http.Request>[];
      final api = GraphCalendarApi(
        accessToken: ({bool force = false}) async => 'token',
        httpClient: MockClient((r) async {
          sent.add(r);
          return http.Response(jsonEncode({'id': 'event-1'}), 201);
        }),
      );
      await api.createEvent(
          duetMeetingDraft(_read(_request(_id(1))), accountId: 'h'));
      // 10:00 on this machine's clock, wherever it runs.
      final utc = DateTime(2026, 12, 19, 10).toUtc();
      String two(int n) => '$n'.padLeft(2, '0');
      expect((jsonDecode(sent.single.body) as Map)['start'], {
        'dateTime': '${utc.year}-${two(utc.month)}-${two(utc.day)}T'
            '${two(utc.hour)}:${two(utc.minute)}:00',
        'timeZone': 'UTC',
      });
    });

    test("an old name of a zone is its modern one, and the database's "
        'other names are taken', () {
      expect(knownZone('Asia/Calcutta'), 'Asia/Kolkata');
      expect(knownZone('US/Eastern'), 'America/New_York');
      expect(knownZone('Israel'), 'Asia/Jerusalem');
      expect(knownZone('Etc/UTC'), 'UTC');
      expect(knownZone('GMT'), 'UTC');
      expect(knownZone('UTC'), 'UTC');
      // Every modern name in the table is one the phone knows.
      for (final MapEntry(:key, :value) in oldZoneNames.entries) {
        expect(knownZone(key), value, reason: key);
      }
      for (final name in [
        'US/Hawaii',
        'Canada/Eastern',
        'Europe/Amsterdam',
        'Japan',
      ]) {
        expect(knownZone(name), name, reason: name);
      }
      expect(knownZone('Mars/Olympus_Mons'), isNull);
      expect(knownZone('GMT+03:00'), isNull);

      // And the instants they stand for.
      DateTime startIn(String zone) => duetMeetingDraft(
            _read(_request(_id(1), timeZone: zone)),
            accountId: 'h',
            deviceZone: 'Asia/Jerusalem',
          ).start;
      expect(startIn('US/Hawaii'), DateTime.utc(2026, 12, 19, 20));
      expect(startIn('Asia/Calcutta'), DateTime.utc(2026, 12, 19, 4, 30));
      expect(startIn('Japan'), DateTime.utc(2026, 12, 19, 1));
      expect(startIn('Europe/Amsterdam'), DateTime.utc(2026, 12, 19, 9));
    });

    test("the zone pickers list the zones' own names alone, as before", () {
      final listed = allTimeZones();
      for (final other in [
        'US/Hawaii',
        'Canada/Eastern',
        'Europe/Amsterdam',
        'Asia/Calcutta',
        'Asia/Saigon',
        'Europe/Kiev',
      ]) {
        expect(listed, isNot(contains(other)), reason: other);
        expect(isTimeZone(other), isFalse, reason: other);
        expect(ianaZoneOf(other), isNull, reason: other);
        expect(isTimeZone(other, links: true), isTrue, reason: other);
      }
      for (final own in [
        'Pacific/Honolulu',
        'America/Toronto',
        'Europe/Brussels',
        'Asia/Tokyo',
        'Asia/Kolkata',
        'Europe/Kyiv',
      ]) {
        expect(listed, contains(own), reason: own);
      }
      expect(listed.every(isTimeZone), isTrue);
      expect(listed.any((z) => z.startsWith('Etc/') || !z.contains('/')),
          isFalse);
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
        'transaction id', () async {
      final requests = [
        _request(_id(0xaaaa)),
        _request(_id(0xbbbb), timeZone: 'Europe/London'),
        _request(_id(0xcccc),
            allDay: true, start: '2026-12-19', end: '2026-12-20'),
        // Fields it never has, in the shapes the calendars take, are not
        // read: nobody is asked, and nothing is held online.
        {
          ..._request(_id(0xdddd)),
          'attendees': [
            {'email': 'someone@example.com', 'name': 'Someone'},
            'other@example.com',
          ],
          'online': true,
          'isOnlineMeeting': true,
          'onlineMeetingProvider': 'teamsForBusiness',
          'conferenceData': {
            'createRequest': {'requestId': 'x'},
          },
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

        // What each calendar is sent.
        final sent = <http.Request>[];
        http.Client server(Map<String, Object?> answer, int status) =>
            MockClient((r) async {
              sent.add(r);
              return http.Response(jsonEncode(answer), status);
            });
        await GraphCalendarApi(
          accessToken: ({bool force = false}) async => 'token',
          httpClient: server({'id': 'event-1'}, 201),
        ).createEvent(draft);
        await GoogleCalendarApi(
          accessToken: ({bool force = false}) async => 'token',
          httpClient: server({'id': json['id']}, 200),
        ).createEvent(draft);
        final posted = [
          for (final r in sent)
            if (r.method == 'POST') jsonDecode(r.body) as Map,
        ];
        expect(posted, hasLength(2), reason: 'one to each, and only one');
        final [graph, google] = posted;
        expect(graph['attendees'], isEmpty);
        expect(graph['isOnlineMeeting'], isFalse);
        expect(graph.containsKey('onlineMeetingProvider'), isFalse);
        expect(graph['transactionId'], json['id']);
        expect(google['attendees'], isEmpty);
        expect(google.containsKey('conferenceData'), isFalse);
        expect(google['id'], json['id']);
        for (final body in posted) {
          expect(jsonEncode(body), isNot(contains('example.com')));
        }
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
      // The calendars' own check of the meeting, and nothing else.
      expect(
          DuetMeetings.reasonFor(ArgumentError('Give the meeting a title.'),
              problem: 'Give the meeting a title.'),
          'It could not be made into a meeting.');
      expect(DuetMeetings.reasonFor(ArgumentError('bad')), isNull);
      expect(
          DuetMeetings.reasonFor(RangeError('Give the meeting a title.'),
              problem: 'Give the meeting a title.'),
          isNull,
          reason: 'a slip in the code passes, and is given up on in a day');
      expect(DuetMeetings.reasonFor(RangeError.index(3, [1])), isNull);
      // Graph's 408 and 409 pass; its other refusals do not.
      expect(DuetMeetings.reasonFor(const CalendarNotTaken('x', status: 408)),
          isNull);
      expect(DuetMeetings.reasonFor(const CalendarNotTaken('x', status: 409)),
          isNull);
      expect(DuetMeetings.reasonFor(const CalendarNotTaken('x', status: 400)),
          'The calendar refused it.');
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

    test("Graph's own answers, as a pass takes them", () async {
      final draft = duetMeetingDraft(_read(_request(_id(1))),
          accountId: 'h', deviceZone: 'Asia/Jerusalem');
      Future<Object> answer(int status) async {
        final api = GraphCalendarApi(
          accessToken: ({bool force = false}) async => 'token',
          httpClient: MockClient((r) async => http.Response(
                jsonEncode({
                  'error': {'code': 'Something', 'message': 'server words'},
                }),
                status,
                headers: {'retry-after': '1'},
              )),
          sleep: (_) async {},
        );
        try {
          await api.createEvent(draft);
        } catch (e) {
          return e;
        }
        fail('HTTP $status made a meeting');
      }

      final throttled = await answer(429);
      expect(throttled,
          isA<CalendarNotTaken>().having((e) => e.throttled, 'throttled', true));
      expect(DuetMeetings.reasonFor(throttled), isNull);
      expect(DuetMeetings.reasonFor(await answer(408)), isNull);
      expect(DuetMeetings.reasonFor(await answer(409)), isNull);
      expect(DuetMeetings.reasonFor(await answer(503)), isNull);
      final consent = await answer(403);
      expect(consent, isA<NeedsSignIn>());
      expect(DuetMeetings.reasonFor(consent), isNull);
      final refused = await answer(400);
      expect(DuetMeetings.reasonFor(refused), 'The calendar refused it.');
      expect(DuetMeetings.causeOf(throttled), 'the calendar was busy');
      expect(DuetMeetings.causeOf(consent), 'the account needed Sign in again');
      expect(DuetMeetings.causeOf(await answer(503)),
          "the calendar couldn't be reached");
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
    late int reportStatus;
    late DateTime now;
    late String here;

    /// The connector: [takeStatus] and [reportStatus] its answers, 0 for
    /// none at all.
    MockClient connector() => MockClient((request) async {
          sent.add(request);
          final body = jsonDecode(request.body) as Map;
          if (body['action'] == 'take') {
            if (takeStatus == 0) throw http.ClientException('no answer');
            if (takeStatus != 200) {
              return http.Response('{"error":"busy"}', takeStatus);
            }
            final out = [...waiting];
            waiting.clear();
            return http.Response(jsonEncode({'requests': out}), 200);
          }
          if (reportStatus == 0) throw http.ClientException('no answer');
          return http.Response(
              jsonEncode({'ok': true, 'unknown': []}), reportStatus);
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
      reportStatus = 200;
      now = DateTime(2026, 12, 13, 9);
      // The phone's zone as the app kept it: one on this machine's clock,
      // so what a test says of the local day holds wherever it runs.
      here = allTimeZones().firstWhere((z) => DuetMeetings.zoneFits(z, now));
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
      final elsewhere =
          allTimeZones().firstWhere((z) => !DuetMeetings.zoneFits(z, now));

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
        'request, in one notice for the account', () async {
      await switchOn();
      // One seen three days ago: long gone from the connector.
      await ui.writeString(
        UiStateKeys.duetMeetingsSeen,
        jsonEncode({
          _id(9): {
            'first': now.subtract(const Duration(days: 3)).toIso8601String(),
            'told': true,
          },
        }),
      );
      engine.failing['Dentist'] = const SignInNeedsConsent('consent');
      // Graph's 403, an administrator's consent missing.
      engine.failing['Review'] = const AuthenticationFailed(
          "Microsoft would not let the app use this account's calendar.");
      waiting.add(_request(_id(1)));
      final first = await meetings().run();
      expect(first.left, 1);
      expect(bodies('report'), isEmpty);
      const waitingNotice = (
        title: "Duet's meetings are waiting",
        body: 'Hadco needs Sign in again',
      );
      (int, String, String, String) told(_Notice n) =>
          (n.id, n.title, n.body, n.payload);
      final said = (
        DuetMeetings.waitingNoticeId(hadco.id),
        waitingNotice.title,
        waitingNotice.body,
        passwordPayload(hadco.id),
      );
      expect(notifier.notices.map(told), [said]);
      expect(notifier.notices.single.colour, hadco.colorValue);

      // Another for the same account: said again, in the first one's place.
      now = now.add(const Duration(minutes: 6));
      waiting.addAll([_request(_id(1)), _request(_id(2), title: 'Review')]);
      expect((await meetings().run()).left, 2);
      expect(notifier.notices.map(told), [said, said]);
      final seen =
          jsonDecode(ui.readString(UiStateKeys.duetMeetingsSeen)!) as Map;
      expect(seen.keys, unorderedEquals([_id(1), _id(2)]),
          reason: 'the old one pruned');
      expect(seen.values.every((s) => (s as Map)['told'] == true), isTrue);

      // Handed out again once the lease is up, and still waiting: not said
      // again.
      now = now.add(const Duration(minutes: 11));
      waiting.addAll([_request(_id(1)), _request(_id(2), title: 'Review')]);
      expect((await meetings().run()).left, 2);
      expect(notifier.notices, hasLength(2));

      expect(notifier.showing.keys, [DuetMeetings.waitingNoticeId(hadco.id)]);

      // Signed in again: added, and said, and the word that it waits taken
      // back.
      engine.failing.clear();
      now = now.add(const Duration(minutes: 11));
      waiting.add(_request(_id(1)));
      expect((await meetings().run()).added, 1);
      expect(notifier.notices.last.title, DuetMeetings.addedTitle);
      expect(notifier.notices.last.id, DuetMeetings.noticeId(_id(1)));
      expect(notifier.showing.keys, [DuetMeetings.noticeId(_id(1))],
          reason: 'no waiting notice left');
    });

    test('one reported added again from what was kept takes back the word '
        'that meetings wait for a sign-in too', () async {
      await switchOn();
      // Added, and its report lost.
      reportStatus = 0;
      waiting.add(_request(_id(5)));
      await meetings().run();
      // Another then held up for a sign-in.
      reportStatus = 200;
      engine.failing['Review'] = const AuthenticationFailed('sign in');
      now = now.add(const Duration(minutes: 6));
      waiting.add(_request(_id(2), title: 'Review'));
      await meetings().run();
      expect(notifier.showing,
          contains(DuetMeetings.waitingNoticeId(hadco.id)));

      now = now.add(const Duration(minutes: 6));
      waiting.add(_request(_id(5)));
      final again = await meetings().run();
      expect((again.added, again.made), (1, false));
      expect(engine.meetings, hasLength(1));
      expect(notifier.showing,
          isNot(contains(DuetMeetings.waitingNoticeId(hadco.id))));
    });

    test('a zone the app is given by another name: the one MyEmail knows, '
        'kept', () async {
      // Asked of the database by this name, it stopped the pass (#review).
      await switchOn();
      waiting.addAll([
        _request(_id(1), title: 'Named', timeZone: 'Asia/Jerusalem'),
        _request(_id(2), title: 'Own'),
        _request(_id(3), title: 'After'),
      ]);
      final result = await meetings().run(zone: 'GMT');
      expect(result.added, 3);
      expect(ui.readString(UiStateKeys.deviceZone), 'UTC');
      expect(engine.meetings.map((m) => m.timeZone), ['UTC', 'UTC', 'UTC']);
    });

    for (final given in ['GMT+03:00', 'Bogus/Zone', '']) {
      test('a zone name the app is given that MyEmail does not know '
          '("$given"): the one kept, as in the background', () async {
        await switchOn();
        waiting.addAll([
          _request(_id(1), title: 'Named', timeZone: 'Asia/Jerusalem'),
          _request(_id(2), title: 'Own'),
          _request(_id(3),
              title: 'Day', allDay: true, start: '2026-12-19',
              end: '2026-12-19'),
        ]);
        final result = await meetings().run(zone: given);
        expect(result.added, 3);
        expect(ui.readString(UiStateKeys.deviceZone), here);
        expect(engine.meetings.map((m) => m.title), ['Named', 'Own', 'Day']);
        expect(engine.meetings[1].timeZone, here);
        expect(engine.meetings[2].timeZone, here);
      });
    }

    test('one that goes wrong in a way not foreseen is left, and the rest '
        'are still added', () async {
      await switchOn();
      engine.failing['Odd'] = StateError('a slip');
      waiting.addAll([
        _request(_id(1), title: 'Before'),
        _request(_id(2), title: 'Odd'),
        _request(_id(3), title: 'After'),
      ]);
      final result = await meetings().run();
      expect((result.added, result.failed, result.left), (2, 0, 1));
      expect(engine.meetings.map((m) => m.title), ['Before', 'After']);
      expect(reported().map((r) => r['id']), [_id(1), _id(3)]);
    });

    test("the phone's own zone named: no zone said after the times; "
        'another: the instants in UTC, and its name after them', () async {
      await switchOn();
      waiting.addAll([
        _request(_id(1), title: 'Own', timeZone: 'Asia/Jerusalem'),
        _request(_id(2), title: 'Rome', timeZone: 'Europe/Rome'),
      ]);
      await meetings().run(zone: 'Asia/Jerusalem');
      final [own, rome] = engine.meetings;
      expect((own.start, own.timeZone),
          (DateTime(2026, 12, 19, 10), 'Asia/Jerusalem'));
      expect((rome.start, rome.timeZone), (DateTime.utc(2026, 12, 19, 9), 'UTC'));
      expect(reported().map((r) => r['when']), [
        'Sat 19 Dec 2026, 10:00–10:30',
        'Sat 19 Dec 2026, 10:00–10:30 (Europe/Rome)',
      ]);
      expect(notifier.notices.map((n) => n.body), [
        'Own · Sat 19 Dec 2026, 10:00–10:30',
        'Rome · Sat 19 Dec 2026, 10:00–10:30 (Europe/Rome)',
      ]);
    });

    test("in the background, the zone kept is tried at each meeting's own "
        'time, not only now', () async {
      await switchOn();
      // A zone with this machine's offset now, in December, and another
      // in July.
      final july = DateTime(2027, 7, 15, 10);
      final winterOnly = allTimeZones().firstWhere(
          (z) => DuetMeetings.zoneFits(z, now) && !DuetMeetings.zoneFits(z, july),
          orElse: () => '');
      if (winterOnly.isEmpty) {
        markTestSkipped("no zone shares this machine's winter alone");
        return;
      }
      await ui.writeString(UiStateKeys.deviceZone, winterOnly);
      waiting.addAll([
        _request(_id(1), title: 'Winter'),
        _request(_id(2),
            title: 'Summer', start: '2027-07-15T10:00', end: '2027-07-15T10:30'),
        _request(_id(3),
            title: 'Summer day', allDay: true, start: '2027-07-15',
            end: '2027-07-15'),
      ]);
      final result = await meetings().run();
      expect(engine.meetings.map((m) => (m.title, m.timeZone)), [
        ('Winter', winterOnly),
        // The phone's own clock then, sent as UTC.
        ('Summer', null),
      ]);
      expect(engine.meetings[1].asSent.start, july.toUtc());
      expect(result.left, 1, reason: 'a whole day waits for the app');

      // The app in front says the phone's zone: tried no more.
      now = now.add(const Duration(minutes: 6));
      waiting.add(_request(_id(3),
          title: 'Summer day', allDay: true, start: '2027-07-15',
          end: '2027-07-15'));
      expect((await meetings().run(zone: winterOnly)).added, 1);
    });

    test('held back for a day by what passes: reported failed, with why',
        () async {
      await switchOn();
      await ui.writeString(UiStateKeys.deviceZone, null);
      engine.failing['Offline'] =
          const ConnectionFailed('Could not reach Microsoft.');
      engine.failing['Sign in'] = const SignInNeedsConsent('consent');
      List<Map<String, Object?>> asked() => [
            _request(_id(1), title: 'Offline'),
            _request(_id(2), title: 'Sign in'),
            _request(_id(3),
                title: 'Day', allDay: true, start: '2026-12-19',
                end: '2026-12-19'),
          ];
      final first = now;
      waiting.addAll(asked());
      expect((await meetings().run()).left, 3);

      now = first.add(const Duration(hours: 19, minutes: 50));
      waiting.addAll(asked());
      expect((await meetings().run()).left, 3);
      expect(bodies('report'), isEmpty);

      now = first.add(DuetMeetings.giveUpAfter);
      waiting.addAll(asked());
      final last = await meetings().run();
      expect((last.failed, last.left), (3, 0));
      expect(reported(), [
        {
          'id': _id(1),
          'state': 'failed',
          'reason': "MyEmail couldn't add it for a day: the calendar "
              "couldn't be reached.",
        },
        {
          'id': _id(2),
          'state': 'failed',
          'reason': "MyEmail couldn't add it for a day: the account needed "
              'Sign in again.',
        },
        {
          'id': _id(3),
          'state': 'failed',
          'reason': "MyEmail couldn't add it for a day: the phone's time "
              "zone wasn't known.",
        },
      ]);
      expect(
          notifier.notices
              .where((n) => n.title == DuetMeetings.failedTitle)
              .map((n) => n.body),
          [
            "Offline: MyEmail couldn't add it for a day: the calendar "
                "couldn't be reached.",
            "Sign in: MyEmail couldn't add it for a day: the account needed "
                'Sign in again.',
            "Day: MyEmail couldn't add it for a day: the phone's time zone "
                "wasn't known.",
          ]);
    });

    test('given up 20 hours after it was asked for where the connector says '
        'when, and sooner than from first seen', () async {
      await switchOn();
      engine.failing['Early'] =
          const ConnectionFailed('Could not reach Microsoft.');
      engine.failing['Unsaid'] =
          const ConnectionFailed('Could not reach Microsoft.');
      engine.failing['Ahead'] =
          const ConnectionFailed('Could not reach Microsoft.');
      final seen = now;
      List<Map<String, Object?>> asked() => [
            // Asked for six hours before this phone first saw it.
            _request(_id(1),
                title: 'Early',
                made: seen.subtract(const Duration(hours: 6))),
            // From a connector that does not say.
            _request(_id(2), title: 'Unsaid'),
            // Said to be later than first seen, by a clock ahead: first
            // seen is sooner.
            _request(_id(3),
                title: 'Ahead', made: seen.add(const Duration(hours: 1))),
          ];
      waiting.addAll(asked());
      expect((await meetings().run()).left, 3);

      now = seen.add(const Duration(hours: 13, minutes: 50));
      waiting.addAll(asked());
      expect((await meetings().run()).left, 3);

      now = seen.add(const Duration(hours: 14));
      waiting.addAll(asked());
      final early = await meetings().run();
      expect((early.failed, early.left), (1, 2));
      expect(reported().single['id'], _id(1));

      now = seen.add(DuetMeetings.giveUpAfter);
      waiting.addAll(asked().skip(1));
      final rest = await meetings().run();
      expect((rest.failed, rest.left), (2, 0));
      expect(reported().map((r) => r['id']), [_id(1), _id(2), _id(3)]);
    });

    test("when it was asked for, as the connector says, or not", () {
      DateTime? made(Object? value) => DuetMeetingRequest.fromJson(
              {..._request(_id(1)), 'made': value})!
          .made;
      final at = DateTime.utc(2026, 12, 13, 7);
      expect(made(at.millisecondsSinceEpoch), at);
      expect(made(at.millisecondsSinceEpoch.toDouble()), at);
      expect(made(null), isNull);
      expect(made('yesterday'), isNull);
      expect(made(-5), isNull);
      expect(made(0), isNull);
      expect(made(1e20), isNull);
      expect(DuetMeetingRequest.fromJson(_request(_id(1)))!.made, isNull);
    });

    test('added before and its report lost: reported again from what was '
        'kept, neither made nor told again', () async {
      await switchOn();
      reportStatus = 503;
      waiting.add(_request(_id(1)));
      final first = await meetings().run();
      expect((first.added, first.made), (1, true));
      expect(engine.meetings, hasLength(1));
      expect(notifier.notices, hasLength(1));

      // Handed out again: once the lease is up, or at once to the device
      // whose take was answered but not heard.
      reportStatus = 0;
      now = now.add(const Duration(minutes: 6));
      waiting.add(_request(_id(1)));
      final second = await meetings().run();
      expect((second.ran, second.added, second.made), (true, 1, false));

      reportStatus = 200;
      now = now.add(const Duration(minutes: 6));
      waiting.add(_request(_id(1)));
      final third = await meetings().run();
      expect((third.added, third.made), (1, false));
      expect(engine.meetings, hasLength(1), reason: 'the calendar not asked');
      expect(notifier.notices, hasLength(1), reason: 'nothing said again');
      expect(reported(), [
        for (var i = 0; i < 3; i++)
          {
            'id': _id(1),
            'state': 'added',
            'when': 'Sat 19 Dec 2026, 10:00–10:30',
          },
      ]);

      // Kept two days, then pruned as the record is next written.
      now = now.add(const Duration(days: 2, minutes: 1));
      waiting.add(_request(_id(2)));
      await meetings().run();
      final seen =
          jsonDecode(ui.readString(UiStateKeys.duetMeetingsSeen)!) as Map;
      expect(seen.keys, [_id(2)]);
    });

    test('out of time: what is left of the batch is left for the next '
        'pass', () async {
      await switchOn();
      // Each meeting takes three minutes to make.
      engine.onCreate = () => now = now.add(const Duration(minutes: 3));
      waiting.addAll([
        for (var i = 1; i <= 5; i++) _request(_id(i), title: 'M$i'),
      ]);
      final result = await meetings().run();
      expect((result.took, result.added, result.left), (5, 3, 2));
      expect(engine.meetings.map((m) => m.title), ['M1', 'M2', 'M3']);
      expect(reported().map((r) => r['id']), [_id(1), _id(2), _id(3)]);
    });

    test('one pass at a time in an isolate', () async {
      await switchOn();
      final hold = Completer<void>();
      final slow = DuetMeetings(
        engine: engine,
        ui: ui,
        secrets: secrets,
        notifier: notifier,
        client: MockClient((request) async {
          await hold.future;
          return http.Response(jsonEncode({'requests': []}), 200);
        }),
        clock: () => now,
      );
      final going = slow.run(force: true);
      await pumpEventQueue();
      expect((await meetings().run(force: true)).ran, isFalse);
      expect(sent, isEmpty);
      hold.complete();
      expect((await going).ran, isTrue);
      expect((await meetings().run(force: true)).ran, isTrue,
          reason: 'free again once it is done');
    });

    test('what the Duet screen is told of the last ask', () async {
      await switchOn();
      DuetMeetingsStatus? status() =>
          DuetMeetingsStatus.from(ui.readString(UiStateKeys.duetMeetingsStatus));

      takeStatus = 401;
      await meetings().run();
      expect((status()?.heard, status()?.at, status()?.added),
          ('key', now, null));

      // Another key put in: asked with again.
      await secrets.writeSecret(DuetUploader.keyName, 'another key');
      takeStatus = 0;
      now = now.add(const Duration(minutes: 6));
      await meetings().run();
      expect((status()?.heard, status()?.at), ('silent', now));

      takeStatus = 200;
      waiting.add(_request(_id(1)));
      now = now.add(const Duration(minutes: 6));
      final added = now;
      await meetings().run();
      expect((status()?.heard, status()?.added), ('ok', added));

      // Nothing new: nothing written.
      now = now.add(const Duration(minutes: 6));
      await meetings().run();
      expect(status()?.at, added);

      // An answer, but not the one asked for.
      takeStatus = 503;
      now = now.add(const Duration(minutes: 6));
      await meetings().run();
      expect((status()?.heard, status()?.status, status()?.at, status()?.added),
          ('error', 503, now, added));

      takeStatus = 0;
      now = now.add(const Duration(minutes: 6));
      await meetings().run();
      expect((status()?.heard, status()?.status, status()?.added),
          ('silent', null, added));
    });

    test('the last ask, as the app and the worker each see it through '
        'their own copy of the settings', () async {
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.empty();
      Future<UiStateStore> copy() async => PrefsUiStateStore(
            await SharedPreferencesWithCache.create(
              cacheOptions: const SharedPreferencesWithCacheOptions(),
            ),
          );
      final app = await copy();
      final worker = await copy();
      await app.writeString(
        UiStateKeys.duet,
        DuetSettings(
          enabled: true,
          server: 'https://connector.example',
          meetingsAccountId: hadco.id,
        ).toJson(),
      );
      await secrets.writeSecret(DuetUploader.keyName, _key);
      DuetMeetings on(UiStateStore store) => DuetMeetings(
            engine: engine,
            ui: store,
            secrets: secrets,
            notifier: notifier,
            client: connector(),
            clock: () => now,
          );

      reportStatus = 0;
      waiting.add(_request(_id(1)));
      expect((await on(app).run(zone: here)).made, isTrue);

      // The worker's copy was read before the app asked.
      now = now.add(const Duration(minutes: 2));
      expect((await on(worker).run()).ran, isFalse);
      expect(bodies('take'), hasLength(1));

      // Its time come, it is handed the same request: what the app added
      // is reported again, not made again.
      reportStatus = 200;
      now = now.add(const Duration(minutes: 4));
      waiting.add(_request(_id(1)));
      final later = await on(worker).run();
      expect((later.ran, later.added, later.made), (true, 1, false));
      expect(engine.meetings, hasLength(1));
      expect(await worker.readFresh(UiStateKeys.deviceZone), here);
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

    test('a key refused, to a take or to an upload: routine takes wait '
        'until it is changed or Send now gets through (#10)', () async {
      await switchOn();
      takeStatus = 401;
      await meetings().run();
      expect(bodies('take'), hasLength(1));
      expect(await DuetUploader.keyRefused(ui, _key), isTrue,
          reason: "the uploads' record, the key being the same");
      now = now.add(const Duration(minutes: 6));
      expect((await meetings().run()).ran, isFalse);
      now = now.add(const Duration(hours: 2));
      expect((await meetings().run()).ran, isFalse);
      expect(bodies('take'), hasLength(1));

      // Send now got through with it.
      await DuetUploader.noteKeyTaken(ui);
      takeStatus = 200;
      now = now.add(const Duration(minutes: 6));
      expect((await meetings().run()).ran, isTrue);
      expect(bodies('take'), hasLength(2));

      // A 403 is the key refused too.
      takeStatus = 403;
      now = now.add(const Duration(minutes: 6));
      await meetings().run();
      expect(await DuetUploader.keyRefused(ui, _key), isTrue);
      await DuetUploader.noteKeyTaken(ui);

      // Refused to an upload: the takes wait as well.
      await DuetUploader.noteRefused(ui, _key, now);
      takeStatus = 200;
      now = now.add(const Duration(minutes: 6));
      expect((await meetings().run()).ran, isFalse);
      expect(bodies('take'), hasLength(3));
      // Asked all the same where it must be, and taken: refused no more.
      expect((await meetings().run(force: true)).ran, isTrue);
      expect(await DuetUploader.keyRefused(ui, _key), isFalse);
      now = now.add(const Duration(minutes: 6));
      expect((await meetings().run()).ran, isTrue);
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

      // Only reported again: nothing new to read.
      now = now.add(const Duration(minutes: 6));
      waiting.add(_request(_id(1)));
      await pass();
      expect(readAgain, [hadco.id]);
      expect(reported().last['state'], 'added');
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

    for (final (heard, said, ok) in [
      ('key', 'The connector refused the upload key · ', false),
      ('silent', "The connector didn't answer · ", false),
      ('error', 'The connector answered with an error (503) · ', false),
      ('ok', 'Last meeting added · ', true),
    ]) {
      testWidgets('under Meetings from Duet, one line of the last ask: '
          '$heard', (tester) async {
        tester.view.physicalSize = const Size(1000, 1600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final engine = SampleMailEngine();
        final hadco = (await tester.runAsync(() => _hadcoOn(engine)))!;
        final ui = MemoryUiStateStore();
        await ui.writeString(
          UiStateKeys.duet,
          DuetSettings(enabled: true, meetingsAccountId: hadco.id).toJson(),
        );
        final at = DateTime(2026, 12, 13, 9, 5);
        await ui.writeString(
          UiStateKeys.duetMeetingsStatus,
          jsonEncode({
            'heard': heard,
            if (heard == 'error') 'status': 503,
            'at': at.toIso8601String(),
            if (heard == 'ok') 'added': at.toIso8601String(),
          }),
        );
        final secrets = MemoryCredentialStore();
        await secrets.writeSecret(DuetUploader.keyName, _key);
        final c = ProviderContainer(overrides: [
          uiStateStoreProvider.overrideWithValue(ui),
          credentialStoreProvider.overrideWithValue(secrets),
          mailEngineProvider.overrideWithValue(engine),
        ]);
        addTearDown(c.dispose);
        await tester.pumpWidget(UncontrolledProviderScope(
          container: c,
          child: const MaterialApp(home: DuetScreen()),
        ));
        await tester.pumpAndSettle();

        final line = find.byKey(const ValueKey('duet-meetings-status'));
        await tester.ensureVisible(line);
        final text = tester.widget<Text>(line);
        expect(text.data, startsWith(said));
        expect(text.data, contains('9:05'));
        final theme = Theme.of(tester.element(line));
        expect(text.style?.color == theme.colorScheme.error, !ok);

        // None named: nothing said of it.
        c.read(duetSettingsProvider.notifier).setMeetingsAccount(null);
        await tester.pumpAndSettle();
        expect(line, findsNothing);
      });
    }

    testWidgets('meetings only: Send now asks for them too, so a key '
        'refused to a take is found taken again', (tester) async {
      tester.view.physicalSize = const Size(1000, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = SampleMailEngine();
      final hadco = (await tester.runAsync(() => _hadcoOn(engine)))!;
      final ui = MemoryUiStateStore();
      // On, no Inbox ticked, Hadco's calendar named.
      await ui.writeString(
        UiStateKeys.duet,
        DuetSettings(
          enabled: true,
          server: 'https://connector.example/',
          meetingsAccountId: hadco.id,
        ).toJson(),
      );
      final secrets = MemoryCredentialStore();
      await secrets.writeSecret(DuetUploader.keyName, _key);
      final notifier = FakeMailNotifier();
      var takeStatus = 401;
      final takes = <http.Request>[];
      MockClient connector() => MockClient((request) async {
            if ((jsonDecode(request.body) as Map)['action'] == 'take') {
              takes.add(request);
              return takeStatus == 200
                  ? http.Response(jsonEncode({'requests': []}), 200)
                  : http.Response('{"error":"key"}', takeStatus);
            }
            return http.Response('{}', 200);
          });
      // A routine take, as the background makes: the key refused.
      var later = DateTime.now();
      Future<void> routineTake() => tester.runAsync(() =>
          takeDuetMeetingsIfDue(engine, ui, secrets, notifier,
              client: connector(), clock: () => later));
      await routineTake();
      expect(takes, hasLength(1));
      expect(await tester.runAsync(() => DuetUploader.keyRefused(ui, _key)),
          isTrue);

      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        credentialStoreProvider.overrideWithValue(secrets),
        mailEngineProvider.overrideWithValue(engine),
        mailNotifierProvider.overrideWithValue(notifier),
        duetUploaderProvider.overrideWith((ref) => DuetUploader(
              engine: engine,
              ui: ui,
              secrets: secrets,
              client: MockClient((_) async => http.Response('{}', 200)),
            )),
        duetMeetingsProvider.overrideWith((ref) => DuetMeetings(
              engine: engine,
              ui: ui,
              secrets: secrets,
              notifier: notifier,
              client: connector(),
            )),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: DuetScreen()),
      ));
      await tester.pumpAndSettle();
      Future<void> sendNow() async {
        final send = find.byKey(const ValueKey('duet-send'));
        await tester.ensureVisible(send);
        await tester.tap(send);
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 300)));
        await tester.pumpAndSettle();
      }

      // Still refused: asked, and said under Meetings from Duet.
      await sendNow();
      expect(takes, hasLength(2));
      expect(await tester.runAsync(() => DuetUploader.keyRefused(ui, _key)),
          isTrue);
      final line = find.byKey(const ValueKey('duet-meetings-status'));
      await tester.ensureVisible(line);
      expect(tester.widget<Text>(line).data,
          startsWith('The connector refused the upload key · '));

      // The connector put right: Send now finds the key taken, and the
      // routine takes go on.
      takeStatus = 200;
      await sendNow();
      expect(takes, hasLength(3));
      expect(await tester.runAsync(() => DuetUploader.keyRefused(ui, _key)),
          isFalse);
      later = DateTime.now().add(const Duration(minutes: 6));
      await routineTake();
      expect(takes, hasLength(4));
    });

    testWidgets('the Settings row says meetings are on with no Inbox sent',
        (tester) async {
      tester.view.physicalSize = const Size(800, 2000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final ui = MemoryUiStateStore();
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(ui),
        mailEngineProvider.overrideWithValue(SampleMailEngine()),
      ]);
      addTearDown(c.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(home: SettingsScreen()),
      ));
      await tester.pumpAndSettle();
      Finder subtitle(String text) => find.descendant(
            of: find.ancestor(
              of: find.text('Claude (Duet)'),
              matching: find.byType(ListTile),
            ),
            matching: find.text(text),
          );
      expect(subtitle('Off'), findsOneWidget);

      final duet = c.read(duetSettingsProvider.notifier);
      duet.setEnabled(true);
      await tester.pumpAndSettle();
      expect(subtitle('Off'), findsOneWidget, reason: 'nothing on yet');

      duet.setMeetingsAccount('acct-side');
      await tester.pumpAndSettle();
      expect(subtitle('Meetings from Duet'), findsOneWidget);

      duet.setSent('acct-personal', true, address: 'personal@example.com');
      await tester.pumpAndSettle();
      expect(
          subtitle('One Inbox sent to your connector, and meetings from '
              'Duet'),
          findsOneWidget);

      duet.setMeetingsAccount(null);
      await tester.pumpAndSettle();
      expect(subtitle('One Inbox sent to your connector'), findsOneWidget);

      duet.setEnabled(false);
      await tester.pumpAndSettle();
      expect(subtitle('Off'), findsOneWidget);
    });
  });

  group('where the passes are', () {
    // Each a call that, left out, no test of the pass itself would miss.
    test("the worker's passes, live and one-off, each take Duet's meetings "
        'after the upload', () {
      final worker =
          File('lib/data/sync/background_worker.dart').readAsStringSync();
      final steps = RegExp(r"stepAfterMail\(\s*'duet upload',[\s\S]*?"
              r"stepAfterMail\(\s*'duet meetings',\s*takeDuetMeetingsIfDue\(")
          .allMatches(worker);
      expect(steps, hasLength(2));
    });

    test("the app takes Duet's meetings wherever it sends to Duet", () {
      final shell = File('lib/ui/shell/app_shell.dart').readAsStringSync();
      expect(
          RegExp(r'unawaited\(_sendToDuet\(\)\);\s*'
                  r'unawaited\(_takeDuetMeetings\(\)\);')
              .allMatches(shell),
          hasLength(2));
      expect('unawaited(_sendToDuet())'.allMatches(shell), hasLength(2));
      expect(shell, contains('await takeDuetMeetingsIfDue('));
    });
  });
}

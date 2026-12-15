import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/data/calendar/device_calendar.dart';
import 'package:myemail/data/mail_engine.dart';
import 'package:myemail/data/sample/sample_mail_engine.dart';
import 'package:myemail/data/ui_state_store.dart';
import 'package:myemail/domain/calendar_invite.dart';
import 'package:myemail/domain/calendar_meeting.dart';
import 'package:myemail/domain/draft.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/state/calendar_providers.dart';
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/messages/invite_card.dart';
import 'package:myemail/ui/messages/reading_pane.dart';

import 'fakes/fake_webview.dart';

/// The card under meeting mail that is not a plain invitation, on screen:
/// a meeting cancelled or moved since, a new time proposed to you as its
/// organiser, an answer. What it says depends on where the account's own
/// calendar has the meeting now, and what it offers on what can be done.
void main() {
  setUpAll(FakeWebViewPlatform.install);

  const uid = '040000008200E00074C5B7101A82E00800000000AB12';

  /// Exchange's definition of the zone it names.
  const eastern = 'BEGIN:VTIMEZONE\r\n'
      'TZID:Eastern Standard Time\r\n'
      'BEGIN:STANDARD\r\nDTSTART:16010101T020000\r\nTZOFFSETFROM:-0400\r\n'
      'TZOFFSETTO:-0500\r\nRRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=1SU;BYMONTH=11\r\n'
      'END:STANDARD\r\n'
      'BEGIN:DAYLIGHT\r\nDTSTART:16010101T020000\r\nTZOFFSETFROM:-0500\r\n'
      'TZOFFSETTO:-0400\r\nRRULE:FREQ=YEARLY;INTERVAL=1;BYDAY=2SU;BYMONTH=3\r\n'
      'END:DAYLIGHT\r\n'
      'END:VTIMEZONE\r\n';

  /// Meeting mail of [method] about one meeting, 7:30 to 8:30 in New York
  /// on Friday 16 October 2026 (11:30 UTC, the same Friday on any phone's
  /// clock), with [extra] lines in its event.
  String mail(
    String method, {
    String start = '20261016T073000',
    String end = '20261016T083000',
    String extra = '',
  }) =>
      'BEGIN:VCALENDAR\r\nMETHOD:$method\r\n$eastern'
      'BEGIN:VEVENT\r\n'
      'UID:$uid\r\n'
      'SUMMARY:Ron and Dana\r\n'
      'DTSTART;TZID=Eastern Standard Time:$start\r\n'
      'DTEND;TZID=Eastern Standard Time:$end\r\n'
      'LOCATION:Room 4\r\n'
      '$extra'
      'END:VEVENT\r\nEND:VCALENDAR\r\n';

  const organisedByDana = 'ORGANIZER;CN=Dana Levi:mailto:dana@example.com\r\n';
  const organisedByMe = 'ORGANIZER;CN=Ron Dvir:mailto:personal@example.com\r\n';

  /// What Outlook sends you when Dana proposes 8:30 to 9:00 for a meeting at
  /// 7:30 to 8:00 ([now] to [nowEnd]), declining it.
  String proposal({
    String now = '20261016T073000',
    String nowEnd = '20261016T080000',
  }) =>
      mail(
        'COUNTER',
        start: '20261016T083000',
        end: '20261016T090000',
        extra: '$organisedByMe'
            'ATTENDEE;PARTSTAT=DECLINED;CN=Dana Levi:mailto:dana@example.com\r\n'
            'X-MS-OLK-ORIGINALSTART;TZID=Eastern Standard Time:$now\r\n'
            'X-MS-OLK-ORIGINALEND;TZID=Eastern Standard Time:$nowEnd\r\n',
      );

  /// The meeting as the account's calendar has it: 7:30 to 8:00 New York
  /// time unless said otherwise.
  CalendarMeeting onCalendar({
    DateTime? start,
    DateTime? end,
    bool cancelled = false,
    bool organiser = false,
  }) =>
      CalendarMeeting(
        accountId: 'acct-personal',
        eventId: 'e-1',
        start: start ?? DateTime.utc(2026, 10, 16, 11, 30),
        end: end ?? DateTime.utc(2026, 10, 16, 12),
        isCancelled: cancelled,
        isOrganizer: organiser,
      );

  final message = MailMessage(
    id: 'acct-personal:INBOX#7',
    accountId: 'acct-personal',
    folderId: 'acct-personal:INBOX',
    uid: 7,
    subject: 'Meeting',
    from: const MailAddress(email: 'dana@example.com', name: 'Dana Levi'),
    to: const [MailAddress(email: 'personal@example.com')],
    date: DateTime(2026, 10, 11),
    preview: '',
  );

  late FakeDeviceCalendar calendar;

  setUp(() => calendar = FakeDeviceCalendar());

  /// The card for [engine]'s message, settled. [before] is handed the
  /// providers before the card is first built.
  Future<void> show(
    WidgetTester tester,
    _MeetingMail engine, {
    void Function(ProviderContainer)? before,
  }) async {
    tester.platformDispatcher.alwaysUse24HourFormatTestValue = true;
    addTearDown(tester.platformDispatcher.clearAlwaysUse24HourTestValue);
    final c = ProviderContainer(overrides: [
      mailEngineProvider.overrideWithValue(engine),
      deviceCalendarProvider.overrideWithValue(calendar),
    ]);
    addTearDown(c.dispose);
    before?.call(c);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: InviteCard(
              message: message,
              invite: CalendarInvite.parse(engine.ics)!,
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  group('a meeting cancelled', () {
    testWidgets('and still on your calendar is taken off with one tap',
        (tester) async {
      final engine = _MeetingMail(mail('CANCEL', extra: organisedByDana))
        ..calendar[uid] = onCalendar(cancelled: true);
      await show(tester, engine);

      expect(find.text('Cancelled'), findsOneWidget);
      expect(find.text('Still on your calendar.'), findsOneWidget);
      expect(find.text('Accept'), findsNothing);
      expect(find.text('Add to calendar'), findsNothing);

      await tester.tap(find.text('Remove from calendar'));
      await tester.pumpAndSettle();

      expect(engine.removedFromCalendar.single.eventId, 'e-1');
      expect(find.text('Removed from your calendar.'), findsWidgets);
      expect(find.text('Remove from calendar'), findsNothing);
    });

    testWidgets('and no longer on your calendar offers nothing',
        (tester) async {
      await show(tester, _MeetingMail(mail('CANCEL', extra: organisedByDana)));

      expect(find.text('Not on your calendar.'), findsOneWidget);
      expect(find.text('Remove from calendar'), findsNothing);
      expect(find.text('Add to calendar'), findsNothing);
    });

    testWidgets('on a calendar the app cannot reach says where instead',
        (tester) async {
      final engine = _MeetingMail(mail('CANCEL', extra: organisedByDana))
        ..lookupFailure = const CalendarUnavailable('No calendar.');
      await show(tester, engine);

      expect(find.textContaining('Remove it in your calendar app.'),
          findsOneWidget);
      expect(find.text('Try again'), findsNothing,
          reason: 'asking again would get the same answer');
      expect(engine.lookups, 1,
          reason: 'said at once, not asked ten times over half a minute');
    });

    testWidgets('when the calendar could not be asked, asks again',
        (tester) async {
      final engine = _MeetingMail(mail('CANCEL', extra: organisedByDana))
        ..lookupFailure = const ConnectionFailed('No connection.');
      await show(tester, engine);

      expect(find.textContaining('Could not check your calendar.'),
          findsOneWidget);
      expect(find.text('Remove from calendar'), findsNothing);

      engine
        ..lookupFailure = null
        ..calendar[uid] = onCalendar(cancelled: true);
      await tester.tap(find.text('Try again'));
      await tester.pumpAndSettle();

      expect(find.text('Still on your calendar.'), findsOneWidget);
      expect(find.text('Remove from calendar'), findsOneWidget);
    });

    testWidgets('that you organised is never offered for taking off',
        (tester) async {
      // On the organiser's calendar a delete cancels it for everyone.
      final engine = _MeetingMail(mail('CANCEL', extra: organisedByMe))
        ..calendar[uid] = onCalendar(organiser: true);
      await show(tester, engine);

      expect(find.text('Remove from calendar'), findsNothing);
    });
  });

  group('an invitation', () {
    String invitation() => mail('REQUEST', extra: organisedByDana);

    testWidgets('cancelled since offers taking it off, not answering it',
        (tester) async {
      final engine = _MeetingMail(invitation())
        ..calendar[uid] = onCalendar(cancelled: true);
      await show(tester, engine);

      expect(find.text('Cancelled since, and still on your calendar.'),
          findsOneWidget);
      expect(find.text('Accept'), findsNothing);
      await tester.tap(find.text('Remove from calendar'));
      await tester.pumpAndSettle();

      expect(engine.removedFromCalendar, hasLength(1));
    });

    testWidgets('moved since says where your calendar has it',
        (tester) async {
      final engine = _MeetingMail(invitation())
        ..calendar[uid] = onCalendar(
          start: DateTime.utc(2026, 10, 16, 14),
          end: DateTime.utc(2026, 10, 16, 15),
        );
      await show(tester, engine);

      expect(find.textContaining('Your calendar has it at'), findsOneWidget);
      expect(find.text('Accept'), findsOneWidget);
    });

    testWidgets('on your calendar at its time says so, and is not added twice',
        (tester) async {
      final engine = _MeetingMail(invitation())
        ..calendar[uid] = onCalendar(end: DateTime.utc(2026, 10, 16, 12, 30));
      await show(tester, engine);

      expect(find.text('On your calendar at this time.'), findsOneWidget);
      expect(find.text('Add to calendar'), findsNothing,
          reason: 'the account\'s calendar has it already');
      expect(find.text('Accept'), findsOneWidget);
    });

    testWidgets('not on your calendar can be added to the phone\'s',
        (tester) async {
      await show(tester, _MeetingMail(invitation()));

      expect(find.text('Add to calendar'), findsOneWidget);
      expect(find.textContaining('calendar.'), findsNothing,
          reason: 'nothing to say about a calendar that does not have it');
    });

    testWidgets('on a calendar that could not be asked is just an invitation',
        (tester) async {
      final engine = _MeetingMail(invitation())
        ..lookupFailure = const ConnectionFailed('No connection.');
      await show(tester, engine);

      expect(find.textContaining('Could not check'), findsNothing,
          reason: 'an invitation does not nag about the calendar');
      expect(find.text('Accept'), findsOneWidget);
      expect(find.text('Add to calendar'), findsOneWidget);
    });

    testWidgets('that could not be fetched is read, and answered next open',
        (tester) async {
      // A meeting request with a deck attached, on a weak signal: the
      // download with the invitation in it would not finish. It was cached
      // without its card for good, and then could not be read at all.
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final engine = _MeetingMail(invitation())..late = true;
      final c = ProviderContainer(overrides: [
        uiStateStoreProvider.overrideWithValue(MemoryUiStateStore()),
        mailEngineProvider.overrideWithValue(engine),
        deviceCalendarProvider.overrideWithValue(calendar),
      ]);
      addTearDown(c.dispose);
      final read = message.copyWith(isRead: true);
      Future<void> open({required bool pane}) async {
        await tester.pumpWidget(UncontrolledProviderScope(
          container: c,
          child: MaterialApp(
            home: Scaffold(
              body: pane ? ReadingPane(message: read) : const SizedBox(),
            ),
          ),
        ));
        await tester.pumpAndSettle();
      }

      await open(pane: true);
      expect(find.byType(InviteCard), findsNothing);
      expect(find.textContaining('Could not load'), findsNothing);

      await open(pane: false);
      await open(pane: true);

      expect(find.byType(InviteCard), findsOneWidget);
      expect(find.text('Accept'), findsOneWidget);
    });

    group('held online (#39)', () {
      const link = 'https://teams.microsoft.com/l/meetup-join/'
          '19%3ameeting_NjQ4%40thread.v2/0';
      const teamsLine = 'X-MICROSOFT-SKYPETEAMSMEETINGURL:$link\r\n';

      testWidgets('has Join, which opens its link as the sheet does',
          (tester) async {
        final opened = _catchLaunches(tester);
        await show(
            tester,
            _MeetingMail(mail('REQUEST',
                extra: '$organisedByDana$teamsLine')));

        expect(find.text('Accept'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('invite-join')));
        await tester.pumpAndSettle();

        expect(opened, [Uri.parse(link).toString()]);
      });

      testWidgets('a Zoom link in what it says is Join too', (tester) async {
        final opened = _catchLaunches(tester);
        await show(
            tester,
            _MeetingMail(mail('REQUEST',
                extra: '${organisedByDana}DESCRIPTION:Join Zoom Meeting\\n'
                    'https://us02web.zoom.us/j/81234567890\r\n')));

        await tester.tap(find.byKey(const ValueKey('invite-join')));
        await tester.pumpAndSettle();

        expect(opened, ['https://us02web.zoom.us/j/81234567890']);
      });

      testWidgets('one a work mailbox has inside Safe Links opens through '
          'Safe Links', (tester) async {
        // Defender's own check runs when it is tapped: Hadco IT's to set.
        const wrapped = 'https://nam12.safelinks.protection.outlook.com/'
            '?url=https%3A%2F%2Fus02web.zoom.us%2Fj%2F81234567890'
            '&data=05%7C02%7C&reserved=0';
        final opened = _catchLaunches(tester);
        await show(
            tester,
            _MeetingMail(mail('REQUEST',
                extra: '${organisedByDana}DESCRIPTION:Join Zoom Meeting'
                    '<$wrapped>\r\n')));

        await tester.tap(find.byKey(const ValueKey('invite-join')));
        await tester.pumpAndSettle();

        expect(opened, [wrapped]);
      });

      testWidgets('but not on its cancellation', (tester) async {
        await show(
            tester,
            _MeetingMail(
                mail('CANCEL', extra: '$organisedByDana$teamsLine')));
        expect(find.text('Cancelled'), findsOneWidget);
        expect(find.byKey(const ValueKey('invite-join')), findsNothing);
      });

      testWidgets('nor on one cancelled since', (tester) async {
        await show(
            tester,
            _MeetingMail(mail('REQUEST', extra: '$organisedByDana$teamsLine'))
              ..calendar[uid] = onCalendar(cancelled: true));
        expect(find.text('Cancelled since, and still on your calendar.'),
            findsOneWidget);
        expect(find.byKey(const ValueKey('invite-join')), findsNothing);
      });

      testWidgets('and an invitation with no link is as it always was',
          (tester) async {
        await show(tester, _MeetingMail(invitation()));
        expect(find.byKey(const ValueKey('invite-join')), findsNothing);
        expect(find.text('Accept'), findsOneWidget);
        expect(find.text('Room 4'), findsOneWidget);
      });
    });

    group('its place (#40)', () {
      final place = find.byKey(const ValueKey('place-link'));

      testWidgets("is a tap from the phone's maps app", (tester) async {
        final opened = _catchLaunches(tester);
        await show(tester, _MeetingMail(invitation()));

        expect(find.descendant(of: place, matching: find.text('Room 4')),
            findsOneWidget);
        await tester.tap(place);
        await tester.pump();
        expect(opened, ['geo:0,0?q=Room+4']);
      });

      testWidgets('but stays as it was where it only names an online meeting',
          (tester) async {
        await show(
            tester,
            _MeetingMail(invitation().replaceFirst(
                'LOCATION:Room 4', 'LOCATION:Microsoft Teams Meeting')));

        expect(find.text('Microsoft Teams Meeting'), findsOneWidget);
        expect(place, findsNothing);
      });
    });
  });

  // Each answer asks first, as Outlook does: Send the response now, Edit
  // the response before sending, or Do not send a response.
  group('answering asks how it goes', () {
    String invitation() => mail('REQUEST', extra: organisedByDana);

    /// Press [answer], then pick [how] from the menu under it.
    Future<void> answer(WidgetTester tester, String answer, Key how) async {
      await tester.tap(find.text(answer));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(how));
      await tester.pumpAndSettle();
    }

    const now = ValueKey('answer-now');
    const edit = ValueKey('answer-edit');
    const quiet = ValueKey('answer-quiet');

    testWidgets('nothing goes until it is asked', (tester) async {
      final engine = _MeetingMail(invitation());
      await show(tester, engine);

      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();

      expect(find.text('Send the response now'), findsOneWidget);
      expect(find.text('Edit the response before sending'), findsOneWidget);
      expect(find.text('Do not send a response'), findsOneWidget);
      expect(engine.inviteAnswers, isEmpty);
    });

    testWidgets('Send the response now tells the organiser, with nothing '
        'more', (tester) async {
      final engine = _MeetingMail(invitation());
      await show(tester, engine);

      await answer(tester, 'Accept', now);

      final given = engine.inviteAnswers.single;
      expect(given.response, InviteResponse.accepted);
      expect(given.note, isEmpty);
      expect(given.send, isTrue);
      expect(find.text('Accepted. The organiser has been told.'),
          findsOneWidget);
      expect(find.text('You accepted'), findsOneWidget);
    });

    testWidgets('Edit the response before sending sends the message with '
        'it', (tester) async {
      final engine = _MeetingMail(invitation());
      await show(tester, engine);

      expect(find.text('Tentative'), findsNothing,
          reason: 'Maybe, as the sheet and the waiting list say it (#93)');
      await answer(tester, 'Maybe', edit);
      expect(find.text('Maybe: Ron and Dana'), findsOneWidget);
      await tester.enterText(
          find.byKey(const ValueKey('answer-note')), '  Running late.  ');
      await tester.tap(find.byKey(const ValueKey('answer-send')));
      await tester.pumpAndSettle();

      final given = engine.inviteAnswers.single;
      expect(given.response, InviteResponse.tentative);
      expect(given.note, 'Running late.');
      expect(given.send, isTrue);
      expect(given.proposal, isNull);
      expect(find.text('Maybe. The organiser has been told.'),
          findsOneWidget);
      expect(find.text('You said maybe'), findsOneWidget,
          reason: 'as the sheet says it');
    });

    testWidgets('Do not send a response answers on the calendar alone',
        (tester) async {
      final engine = _MeetingMail(invitation())
        ..answersQuietly.add('acct-personal')
        ..calendar[uid] = onCalendar();
      await show(tester, engine);

      await answer(tester, 'Decline', quiet);

      final given = engine.inviteAnswers.single;
      expect(given.response, InviteResponse.declined);
      expect(given.send, isFalse);
      expect(given.note, isEmpty);
      expect(find.text('Declined. The organiser was not told.'),
          findsOneWidget);
    });

    testWidgets('Do not send a response is greyed, saying why, where the '
        'account answers by mail', (tester) async {
      final engine = _MeetingMail(invitation());
      await show(tester, engine);

      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();

      expect(tester.widget<PopupMenuItem<Object?>>(find.byKey(quiet)).enabled,
          isFalse);
      expect(find.text('This account answers by mail.'), findsOneWidget);
      await tester.tap(find.byKey(now));
      await tester.pumpAndSettle();
      expect(engine.inviteAnswers.single.send, isTrue);
    });

    testWidgets('and where the calendar does not have the meeting',
        (tester) async {
      final engine = _MeetingMail(invitation())
        ..answersQuietly.add('acct-personal');
      await show(tester, engine);

      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();

      expect(tester.widget<PopupMenuItem<Object?>>(find.byKey(quiet)).enabled,
          isFalse);
      expect(find.text("It isn't on your calendar."), findsOneWidget);
    });

    testWidgets('backing out of either question answers nothing',
        (tester) async {
      final engine = _MeetingMail(invitation());
      await show(tester, engine);

      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();
      expect(find.text('Send the response now'), findsNothing);

      await answer(tester, 'Decline', edit);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(engine.inviteAnswers, isEmpty);
      expect(find.text('Accept'), findsOneWidget);
    });

    testWidgets('begun on the notification, it is asked as the card opens',
        (tester) async {
      final engine = _MeetingMail(invitation());
      await show(
        tester,
        engine,
        before: (c) => c
            .read(askedAnswerProvider.notifier)
            .ask(message.id, InviteResponse.declined),
      );

      // A dialog, there being no button pressed to drop a menu from.
      expect(find.text('Decline: Ron and Dana'), findsOneWidget);
      expect(engine.inviteAnswers, isEmpty);
      await tester.tap(find.byKey(now));
      await tester.pumpAndSettle();

      expect(engine.inviteAnswers.single.response, InviteResponse.declined);
      expect(engine.inviteAnswers.single.send, isTrue);
    });

    testWidgets('a new time is offered only where the account can propose '
        'one', (tester) async {
      await show(tester, _MeetingMail(invitation()));
      expect(find.byKey(const ValueKey('more-answers')), findsNothing);
    });

    Future<void> choose(WidgetTester tester, String entry) async {
      await tester.tap(find.byKey(const ValueKey('more-answers')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(entry));
      await tester.pumpAndSettle();
    }

    testWidgets('a new time goes as a tentative answer with the time, the '
        'meeting\'s length kept', (tester) async {
      final engine = _MeetingMail(invitation())
        ..proposesNewTimes.add('acct-personal');
      await show(tester, engine);

      await choose(tester, 'Propose a new time…');
      expect(find.text('Propose a new time'), findsOneWidget);
      expect(
          find.descendant(
            of: find.byType(SegmentedButton<InviteResponse>),
            matching: find.byType(Text),
          ),
          findsNWidgets(2));
      for (final word in ['Maybe', 'Decline']) {
        expect(
            find.descendant(
              of: find.byType(SegmentedButton<InviteResponse>),
              matching: find.text(word),
            ),
            findsOneWidget,
            reason: word);
      }
      // Nine fifteen, typed into the clock.
      await tester.tap(find.byKey(const ValueKey('propose-start')));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Switch to text input mode'));
      await tester.pumpAndSettle();
      final clock = find.descendant(
        of: find.byType(TimePickerDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(clock.first, '9');
      await tester.enterText(clock.last, '15');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'Mornings suit me.',
      );
      await tester.tap(find.byKey(const ValueKey('propose-send')));
      await tester.pumpAndSettle();

      final day = DateTime.utc(2026, 10, 16, 11, 30).toLocal();
      final start = DateTime(day.year, day.month, day.day, 9, 15);
      final answer = engine.inviteAnswers.single;
      expect(answer.response, InviteResponse.tentative);
      expect(answer.proposal?.start, start);
      expect(answer.proposal?.end, start.add(const Duration(hours: 1)));
      expect(answer.note, 'Mornings suit me.');
      expect(
        find.text('Maybe, with a new time proposed. The organiser has '
            'been told.'),
        findsOneWidget,
      );
    });

    testWidgets('a new time can go with a decline', (tester) async {
      final engine = _MeetingMail(invitation())
        ..proposesNewTimes.add('acct-personal');
      await show(tester, engine);

      await choose(tester, 'Propose a new time…');
      await tester.tap(find.descendant(
        of: find.byType(SegmentedButton<InviteResponse>),
        matching: find.text('Decline'),
      ));
      await tester.tap(find.byKey(const ValueKey('propose-send')));
      await tester.pumpAndSettle();

      final answer = engine.inviteAnswers.single;
      expect(answer.response, InviteResponse.declined);
      expect(answer.proposal!.start.toUtc(), DateTime.utc(2026, 10, 16, 11, 30),
          reason: "the meeting's own time, unless another is chosen");
    });
  });

  group('a new time proposed', () {
    testWidgets('shows who, the time now and the time proposed',
        (tester) async {
      final engine = _MeetingMail(proposal())
        ..calendar[uid] = onCalendar(organiser: true);
      await show(tester, engine);

      expect(find.text('New time proposed'), findsOneWidget);
      expect(find.text('Dana Levi declined and proposed a new time.'),
          findsOneWidget);
      expect(find.textContaining('Current: Fri 16 Oct 2026'), findsOneWidget);
      expect(find.textContaining('Proposed: Fri 16 Oct 2026'), findsOneWidget);
      expect(find.text('Accept proposal'), findsOneWidget);
      expect(find.text('Decline proposal'), findsOneWidget);
      expect(find.text('Accept'), findsNothing);
      expect(find.text('Add to calendar'), findsNothing);
    });

    testWidgets('Accept proposal asks first, then moves the meeting',
        (tester) async {
      final engine = _MeetingMail(proposal())
        ..calendar[uid] = onCalendar(organiser: true);
      await show(tester, engine);

      await tester.tap(find.text('Accept proposal'));
      await tester.pumpAndSettle();
      expect(find.text('Move the meeting?'), findsOneWidget);
      await tester.tap(find.text('Move it'));
      await tester.pumpAndSettle();

      final moved = engine.moved.single;
      expect(moved.meeting.eventId, 'e-1');
      expect(moved.proposal.start, DateTime.utc(2026, 10, 16, 12, 30));
      expect(find.textContaining('Moved to the time proposed'), findsOneWidget);
      expect(find.text('Accept proposal'), findsNothing);
      expect(find.text('Decline proposal'), findsNothing);
    });

    testWidgets('Cancel in the question moves nothing', (tester) async {
      final engine = _MeetingMail(proposal())
        ..calendar[uid] = onCalendar(organiser: true);
      await show(tester, engine);

      await tester.tap(find.text('Accept proposal'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(engine.moved, isEmpty);
      expect(find.text('Accept proposal'), findsOneWidget);
    });

    testWidgets('Decline proposal tells the proposer, in your name',
        (tester) async {
      final engine = _MeetingMail(proposal())
        ..calendar[uid] = onCalendar(organiser: true);
      // On the real clock: the sample engine's own delay is a timer, which
      // the test's clock would hold until the first pump.
      await tester.runAsync(() => engine.updateAccount(
            accountId: 'acct-personal',
            senderName: 'Ron Dvir',
          ));
      await show(tester, engine);

      await tester.tap(find.text('Decline proposal'));
      await tester.pumpAndSettle();

      final draft = engine.sentDrafts.single;
      expect(draft.to.single.email, 'dana@example.com');
      expect(draft.subject, 'New time declined: Ron and Dana');
      expect(draft.htmlBody, contains('Ron Dvir declined the new time'));
      expect(draft.htmlBody, contains('The meeting stays at'));
      expect(draft.originalMessageId, message.id);
      expect(draft.kind, ComposeKind.reply);
      expect(draft.calendarReply, isNull,
          reason: 'Outlook reads no calendar part that says no to one');
      expect(find.text('You declined it, and Dana Levi has been told.'),
          findsOneWidget);
      expect(engine.moved, isEmpty);
    });

    testWidgets('already at the time proposed offers nothing more',
        (tester) async {
      final engine = _MeetingMail(proposal())
        ..calendar[uid] = onCalendar(
          start: DateTime.utc(2026, 10, 16, 12, 30),
          end: DateTime.utc(2026, 10, 16, 13),
          organiser: true,
        );
      await show(tester, engine);

      expect(find.text('Your calendar already has the time proposed.'),
          findsOneWidget);
      expect(find.text('Accept proposal'), findsNothing);
      expect(find.text('Decline proposal'), findsNothing);
    });

    testWidgets('of the time it has already offers nothing', (tester) async {
      // Outlook lets one through: "proposed" for the time it already has.
      final engine = _MeetingMail(
        proposal(now: '20261016T083000', nowEnd: '20261016T090000'),
      )..calendar[uid] = onCalendar(organiser: true);
      await show(tester, engine);

      expect(find.text('The time proposed is the time it has now.'),
          findsOneWidget);
      expect(find.text('Accept proposal'), findsNothing);
      expect(find.text('Decline proposal'), findsNothing);
    });

    testWidgets('for someone else\'s meeting cannot be accepted here',
        (tester) async {
      final engine = _MeetingMail(proposal())..calendar[uid] = onCalendar();
      await show(tester, engine);

      expect(find.text('Only its organiser can move it.'), findsOneWidget);
      expect(find.text('Accept proposal'), findsNothing);
      expect(find.text('Decline proposal'), findsOneWidget);
    });

    testWidgets('for a meeting not on your calendar can only be declined',
        (tester) async {
      await show(tester, _MeetingMail(proposal()));

      expect(find.text('The meeting is not on your calendar.'), findsOneWidget);
      expect(find.textContaining('Current: '), findsOneWidget,
          reason: 'the time it had, as the proposer saw it');
      expect(find.text('Accept proposal'), findsNothing);
      expect(find.text('Decline proposal'), findsOneWidget);
    });
  });

  testWidgets('an answer says who answered and how, and offers nothing',
      (tester) async {
    final engine = _MeetingMail(mail(
      'REPLY',
      extra: '$organisedByMe'
          'ATTENDEE;PARTSTAT=ACCEPTED;CN=Dana Levi:mailto:dana@example.com\r\n',
    ));
    await show(tester, engine);

    expect(find.text('Accepted'), findsOneWidget);
    expect(find.text('Dana Levi'), findsOneWidget);
    expect(find.byType(FilledButton), findsNothing);
    expect(find.byType(OutlinedButton), findsNothing);
    expect(find.text('Add to calendar'), findsNothing,
        reason: 'an answer is not an event to keep');
    expect(engine.lookups, 0, reason: 'nothing on the calendar to check');
  });

  group('the middle answer is Maybe on screen (#93)', () {
    testWidgets("someone's answer of maybe", (tester) async {
      await show(
          tester,
          _MeetingMail(mail(
            'REPLY',
            extra: '$organisedByMe'
                'ATTENDEE;PARTSTAT=TENTATIVE;CN=Dana Levi:'
                'mailto:dana@example.com\r\n',
          )));
      expect(find.text('Maybe'), findsOneWidget);
      expect(find.textContaining('Tentative'), findsNothing);
    });

    testWidgets('a new time proposed with a maybe', (tester) async {
      await show(
          tester,
          _MeetingMail(mail(
            'COUNTER',
            start: '20261016T083000',
            end: '20261016T090000',
            extra: '$organisedByMe'
                'ATTENDEE;PARTSTAT=TENTATIVE;CN=Dana Levi:'
                'mailto:dana@example.com\r\n'
                'X-MS-OLK-ORIGINALSTART;TZID=Eastern Standard Time:'
                '20261016T073000\r\n'
                'X-MS-OLK-ORIGINALEND;TZID=Eastern Standard Time:'
                '20261016T080000\r\n',
          ))
            ..calendar[uid] = onCalendar(organiser: true));
      expect(find.text('Dana Levi said maybe and proposed a new time.'),
          findsOneWidget);
    });

    test("what goes to the organiser keeps Outlook's word, Tentative", () {
      final invite =
          CalendarInvite.parse(mail('REQUEST', extra: organisedByDana))!;
      expect(inviteReplySubject(invite, InviteResponse.tentative),
          'Tentative: Ron and Dana');
      expect(InviteResponse.tentative.partStat, 'TENTATIVE');
      expect(
          iMipReply(invite,
              attendee: const MailAddress(email: 'personal@example.com'),
              response: InviteResponse.tentative),
          contains('PARTSTAT=TENTATIVE'));
    });
  });

  group('the mail that declines a time proposed', () {
    final proposed = CalendarInvite.parse(proposal())!;

    test('says when the meeting stays, as the calendar has it', () {
      final draft = proposalDeclinedDraft(
        message: message,
        proposal: proposed,
        senderName: 'Ron Dvir',
        meeting: onCalendar(organiser: true),
      );

      expect(draft.accountId, 'acct-personal');
      expect(draft.to.single.display, 'Dana Levi');
      expect(draft.htmlBody, startsWith('<p>Ron Dvir declined the new time '
          'you proposed for Ron and Dana, Fri 16 Oct 2026, '));
      expect(draft.htmlBody, contains('<p>The meeting stays at Fri 16 Oct 2026'));
    });

    test('or as the proposer saw it, where the calendar was not asked', () {
      final draft = proposalDeclinedDraft(
        message: message,
        proposal: proposed,
        senderName: '  ',
      );

      expect(draft.htmlBody, startsWith('<p>The organiser declined'));
      expect(draft.htmlBody, contains('The meeting stays at'));
    });

    test('a name with markup in it is text', () {
      final draft = proposalDeclinedDraft(
        message: message,
        proposal: proposed,
        senderName: 'Ron <b>Dvir</b>',
      );

      expect(draft.htmlBody, contains('Ron &lt;b&gt;Dvir&lt;/b&gt;'));
    });
  });
}

/// What the card's links open, kept instead of opened.
List<String> _catchLaunches(WidgetTester tester) {
  final opened = <String>[];
  const launcher = MethodChannel('plugins.flutter.io/url_launcher');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    launcher,
    (call) async {
      opened.add('${(call.arguments as Map)['url']}');
      return true;
    },
  );
  addTearDown(() => tester.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(launcher, null));
  return opened;
}

/// The sample engine with one message, carrying [ics], whose lookups can be
/// made to fail, and which keeps what it is asked to send.
class _MeetingMail extends SampleMailEngine {
  _MeetingMail(this.ics);

  final String ics;
  final List<Draft> sentDrafts = [];

  /// Whether the first open meets an invitation that could not be fetched.
  bool late = false;
  int opened = 0;

  /// Thrown by [meetingOnCalendar] while set.
  Object? lookupFailure;
  int lookups = 0;

  @override
  Future<MailBody> loadMessageBody(String messageId) async {
    opened++;
    if (late && opened == 1) {
      return const MailBody(text: 'Meeting.', calendarPending: true);
    }
    return MailBody(text: 'Meeting.', calendar: ics);
  }

  @override
  Future<CalendarMeeting?> meetingOnCalendar(
    String messageId,
    CalendarInvite invite,
  ) async {
    lookups++;
    final failure = lookupFailure;
    if (failure != null) throw failure;
    return super.meetingOnCalendar(messageId, invite);
  }

  @override
  Future<void> sendDraft(
    Draft draft, {
    void Function()? onAccepted,
  }) async => sentDrafts.add(draft);
}

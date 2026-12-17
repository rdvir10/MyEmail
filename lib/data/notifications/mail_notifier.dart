import 'package:flutter/foundation.dart';

import '../../domain/account.dart';
import '../../domain/mail_folder.dart';
import '../../domain/mail_message.dart';
import '../../domain/meeting_alerts.dart' show DayReminder, MeetingReminder;
import '../../domain/own_words.dart';

/// A message as the car is given it: what Android Auto shows and reads out
/// in place of the phone's subject and preview. See [MailNotification.car].
@immutable
class CarForm {
  const CarForm({
    required this.from,
    required this.parts,
    this.replyAll = false,
  });

  /// Who it is from, and the account it came to: "Dana Levi to Hadco".
  /// Android Auto shows and says one name for a message, the sender's, so
  /// the account is said in it.
  final String from;

  /// What is read out, in order: the subject and the message's own words,
  /// in parts short enough that Android cuts none (see [wordsForCar]).
  final List<String> parts;

  /// Whether the one reply Android Auto offers goes to everyone on the
  /// message, not the sender alone: Settings, Notifications, In the car.
  final bool replyAll;

  /// [message] for the car, to [account]: its own words from [body], or
  /// from its preview where the body could not be had.
  factory CarForm.forMessage(
    MailMessage message,
    Account account, {
    MailBody? body,
    bool replyAll = false,
  }) =>
      CarForm(
        from: '${message.from.display} to ${account.displayName}',
        parts: wordsForCar(
          subject: message.subject,
          text: body?.text,
          html: body?.html,
          preview: message.preview,
        ),
        replyAll: replyAll,
      );
}

/// One notification, already reduced to what a notification can show.
@immutable
class MailNotification {
  const MailNotification({
    required this.id,
    required this.title,
    required this.body,
    required this.payload,
    required this.when,
    this.invitation = false,
    bool meeting = false,
    this.silent = false,
    this.car,
  }) : meeting = meeting || invitation;

  /// Stable for a given message. Android knows a notification by this and
  /// the message id together (see [MailNotifier.withdraw]), which is how one
  /// message's notification is found again to be taken down.
  final int id;

  /// Who it is from. The sender's name where there is one, their address
  /// otherwise; the subject goes in the body, as every mail app does it.
  final String title;
  final String body;

  /// The message id, so tapping the notification can open that message.
  final String payload;

  final DateTime when;

  /// An invitation to a meeting, answered from the notification with
  /// Accept and Decline rather than deleted from it.
  final bool invitation;

  /// Mail about a meeting of any kind: an invitation, an update, a
  /// cancellation, someone's answer. It wears the calendar's icon rather
  /// than the envelope. Always true of an [invitation].
  final bool meeting;

  /// Posted without a sound, a vibration or a pop-up, in the notifications
  /// all the same: new mail while you are in a meeting, for an account
  /// quiet in meetings (calendar idea #70).
  final bool silent;

  /// What Android Auto is given of it, while the phone is on a car's
  /// screen: with it the notification is a conversation Android Auto shows,
  /// reads out and takes an answer to. Null anywhere else, and the
  /// notification is as it always was.
  final CarForm? car;

  /// Android notification ids are 32-bit signed and there is no id registry to
  /// allocate from, so the message id is hashed into that space. Each row is
  /// posted with the message id as its tag as well, so two messages whose ids
  /// collide still get a row each. Their buttons used to be shared too, so a
  /// Delete on one could delete the other; the plugin now makes each button's
  /// intent unique by tag (third_party/flutter_local_notifications/MYEMAIL.md).
  static int idForMessage(String messageId) => messageId.hashCode & 0x7fffffff;

  factory MailNotification.forMessage(
    MailMessage message, {
    bool invitation = false,
    bool silent = false,
    CarForm? car,
  }) {
    final subject = message.subject.trim();
    final preview = message.preview.trim();
    return MailNotification(
      id: idForMessage(message.id),
      title: message.from.display,
      body: [
        if (subject.isEmpty) '(No subject)' else subject,
        if (preview.isNotEmpty) preview,
      ].join('\n'),
      payload: message.id,
      when: message.date,
      invitation: invitation,
      meeting: message.isMeeting,
      silent: silent,
      car: car,
    );
  }
}

/// Posting new-mail notifications, behind an interface so the background pass
/// can be tested without a platform channel.
abstract class MailNotifier {
  /// Create the channel and ask for permission if it has not been granted.
  /// Safe to call more than once.
  Future<void> ensureReady();

  /// Ask the user for notification permission, returning whether it is now
  /// granted. Android 13 and later refuse to show anything without it.
  Future<bool> requestPermission();

  /// Whether notifications are permitted at the OS level. A user who turned
  /// them off in Android settings has overruled the in-app switch, and the
  /// settings screen has to say so rather than claim the feature is on.
  Future<bool> isPermitted();

  /// Whether Android Auto has the phone on a car's screen now. False where
  /// it cannot be told. Never throws.
  Future<bool> inCar();

  /// Post one batch: the messages, plus a summary row that groups them under
  /// the account they arrived in.
  Future<void> showNewMail({
    required Account account,
    required MailFolder folder,
    required List<MailNotification> notifications,
  });

  /// Take down every new-mail notification, and the account summaries
  /// over them: notifications, or sync, switched off. A reminder still to
  /// go off (Follow Up's, a meeting's, the agenda, a password's) and any
  /// other notice are left as they are.
  ///
  /// Never throws.
  Future<void> cancelAll();

  /// The messages that have a new-mail notification showing, by message id.
  Future<Set<String>> shownMessageIds();

  /// Take down the new-mail notifications of the messages [which] picks out:
  /// read, moved or deleted since they were announced. Left up, their
  /// buttons act on mail that is no longer there, and Delete says it failed.
  /// An account's summary row goes too once nothing is left under it.
  ///
  /// Never throws. A notification that could not be taken down is not a
  /// reason for the delete that prompted it to fail.
  Future<void> withdraw(bool Function(String messageId) which);

  /// Take down every account summary with nothing left under it, counting
  /// the messages in [gone] as already down.
  ///
  /// A notification's button takes down its own row, natively, before any of
  /// this app's code runs; Android then leaves the group's summary up on its
  /// own, saying "1 new message" and naming the mail just deleted, which
  /// looks exactly like a Delete that did nothing. [gone] is there because
  /// that native cancel may not have landed yet when this looks.
  ///
  /// Never throws.
  Future<void> dropEmptySummaries({Set<String> gone = const {}});

  /// The message id a notification tap launched the app with, if any. Consumed
  /// once: asking twice returns null, so a rebuild does not reopen it.
  Future<String?> takeLaunchPayload();

  /// A reminder at [at], Follow Up's Add Reminder: a notification Android
  /// shows then whether the app is running or not, whose tap opens
  /// [payload], a message id, as a new-mail notification's does. False
  /// where it could not be set.
  Future<bool> scheduleReminder({
    required int id,
    required DateTime at,
    required String title,
    required String body,
    required String payload,
  });

  /// The reminder [id] taken back, shown or not: Follow Up's, a meeting's
  /// or the morning's agenda.
  Future<void> cancelReminder(int id);

  /// [reminder], a meeting's, at its time: the meeting's title, when and
  /// where it is, a count down to its start, and Join, Running late and
  /// Snooze where each can be done. A tap opens the meeting. Gone by
  /// itself once the meeting is over. False where it could not be set.
  Future<bool> scheduleMeetingReminder(MeetingReminder reminder);

  /// [reminder], a day's all-day events', at its time: "Today: …" or
  /// "Tomorrow: …", and the events by name. A tap opens the calendar on
  /// the day. Gone by itself at [DayReminder.until]. False where it could
  /// not be set.
  Future<bool> scheduleDayReminder(DayReminder reminder);

  /// The morning's agenda at [at]: [title] and [body], with [lines] when
  /// it is opened out. A tap opens [payload], the calendar on its day.
  Future<bool> scheduleAgenda({
    required int id,
    required DateTime at,
    required String title,
    required String body,
    required List<String> lines,
    required String payload,
  });

  /// A word about a meeting Duet asked for, shown now: added to the
  /// calendar, or not. [colour] is its account's, where it has one. A tap
  /// opens [payload], the calendar on the meeting's day. Never throws.
  Future<void> showMeetingNotice({
    required int id,
    required String title,
    required String body,
    required String payload,
    int? colour,
  });
}

/// Records instead of posting. Used by the tests and by the browser preview,
/// which has no notifications at all.
class FakeMailNotifier implements MailNotifier {
  FakeMailNotifier({this.permitted = true});

  bool permitted;
  int readyCalls = 0;
  final List<({Account account, MailFolder folder, List<MailNotification> notifications})>
      batches = [];

  List<MailNotification> get posted =>
      [for (final b in batches) ...b.notifications];

  @override
  Future<void> ensureReady() async => readyCalls++;

  /// How many times Android's permission dialog would have been shown.
  int permissionRequests = 0;

  @override
  Future<bool> requestPermission() async {
    permissionRequests++;
    return permitted;
  }

  @override
  Future<bool> isPermitted() async => permitted;

  /// Whether the phone is taken to be in a car. Set by a test.
  bool car = false;

  /// How many times it was asked.
  int carAsked = 0;

  @override
  Future<bool> inCar() async {
    carAsked++;
    return car;
  }

  @override
  Future<void> showNewMail({
    required Account account,
    required MailFolder folder,
    required List<MailNotification> notifications,
  }) async {
    batches.add((account: account, folder: folder, notifications: notifications));
    withdrawn.removeAll([for (final n in notifications) n.payload]);
  }

  /// The messages whose notifications have been taken down.
  final Set<String> withdrawn = {};

  @override
  Future<Set<String>> shownMessageIds() async =>
      {for (final n in posted) n.payload}.difference(withdrawn);

  @override
  Future<void> withdraw(bool Function(String messageId) which) async =>
      withdrawn.addAll((await shownMessageIds()).where(which));

  /// What each call to [dropEmptySummaries] counted as gone.
  final List<Set<String>> summaryDrops = [];

  @override
  Future<void> dropEmptySummaries({Set<String> gone = const {}}) async =>
      summaryDrops.add(gone);

  /// How many times all the new mail showing was taken down. The reminders
  /// stay, as they do on Android.
  int cancelAllCalls = 0;

  @override
  Future<void> cancelAll() async {
    cancelAllCalls++;
    batches.clear();
  }

  /// The reminders set and not taken back, by id, for tests to look at.
  final Map<int, ({DateTime at, String title, String body, String payload})>
      reminders = {};

  @override
  Future<bool> scheduleReminder({
    required int id,
    required DateTime at,
    required String title,
    required String body,
    required String payload,
  }) async {
    reminders[id] = (at: at, title: title, body: body, payload: payload);
    return true;
  }

  @override
  Future<void> cancelReminder(int id) async {
    reminders.remove(id);
    meetingReminders.remove(id);
    agendas.remove(id);
    dayReminders.remove(id);
    showing.remove(id);
  }

  /// The meetings' reminders set and not taken back, by id.
  final Map<int, MeetingReminder> meetingReminders = {};

  @override
  Future<bool> scheduleMeetingReminder(MeetingReminder reminder) async {
    meetingReminders[reminder.id] = reminder;
    return true;
  }

  /// The all-day events' reminders set and not taken back, by id.
  final Map<int, DayReminder> dayReminders = {};

  @override
  Future<bool> scheduleDayReminder(DayReminder reminder) async {
    dayReminders[reminder.id] = reminder;
    return true;
  }

  /// The morning agendas set and not taken back, by id.
  final Map<int, ({DateTime at, String title, String body, List<String> lines, String payload})>
      agendas = {};

  @override
  Future<bool> scheduleAgenda({
    required int id,
    required DateTime at,
    required String title,
    required String body,
    required List<String> lines,
    required String payload,
  }) async {
    agendas[id] =
        (at: at, title: title, body: body, lines: lines, payload: payload);
    return true;
  }

  /// The words about Duet's meetings shown, in order.
  final List<({int id, String title, String body, String payload, int? colour})>
      notices = [];

  /// Those still in the shade, by id: each in the place of any before it
  /// of the same id, and gone once taken back.
  final Map<int, ({String title, String body})> showing = {};

  @override
  Future<void> showMeetingNotice({
    required int id,
    required String title,
    required String body,
    required String payload,
    int? colour,
  }) async {
    notices.add(
        (id: id, title: title, body: body, payload: payload, colour: colour));
    showing[id] = (title: title, body: body);
  }

  /// What a tapped notification carried. Set by a test; read once.
  String? launchPayload;

  @override
  Future<String?> takeLaunchPayload() async {
    final payload = launchPayload;
    launchPayload = null;
    return payload;
  }
}

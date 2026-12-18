import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/data/notifications/android_mail_notifier.dart';
import 'package:myemail/data/notifications/mail_notifier.dart';
import 'package:myemail/data/notifications/notification_action_isolate.dart';
import 'package:myemail/data/notifications/notification_actions.dart';
import 'package:myemail/data/notifications/pending_actions.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/folder_capabilities.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:myemail/domain/mail_folder.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/domain/own_words.dart';

/// New mail as Android Auto takes it: a conversation with one reply and a
/// mark as read it can press by itself. What Android Auto asks is written
/// at developer.android.com/training/cars/communication/notification-messaging;
/// each test here is one of its conditions, or something the phone's own
/// notification must keep.
void main() {
  const account = Account(
    id: 'a',
    displayName: 'Hadco',
    emailAddress: 'ron@example.com',
    provider: MailProvider.gmail,
    authMethod: AuthMethod.appPassword,
    colorValue: 0xFF336699,
  );
  const inbox = MailFolder(
    id: 'a:INBOX',
    accountId: 'a',
    name: 'INBOX',
    path: 'INBOX',
    capabilities: FolderCapabilities.systemFolder(),
    role: FolderRole.inbox,
  );
  final message = MailMessage(
    id: 'a:INBOX#7',
    accountId: 'a',
    folderId: 'a:INBOX',
    uid: 7,
    subject: 'Re: Lunch',
    from: const MailAddress(email: 'dana@example.com', name: 'Dana Levi'),
    to: const [MailAddress(email: 'ron@example.com')],
    date: DateTime(2026, 12, 17, 9, 30),
    preview: 'Noon it is. On Thu, 22 Oct 2026 at 10:00, Dana Levi '
        '<dana@example.com> wrote: > Lunch on Friday?',
  );
  const body = MailBody(
    text: 'Noon it is.\n\nOn Thu, 22 Oct 2026 at 10:00, Dana Levi '
        '<dana@example.com> wrote:\n> Lunch on Friday?\n',
  );

  late _Plugin plugin;
  late AndroidMailNotifier notifier;

  setUp(() {
    plugin = _Plugin();
    notifier = AndroidMailNotifier(
      plugin: plugin,
      drawBadge: (_) async => null,
      postingMarks: () async => null,
    );
  });

  Future<AndroidNotificationDetails> posted(MailNotification n) async {
    await notifier.showNewMail(
      account: account,
      folder: inbox,
      notifications: [n],
    );
    return plugin.shown[n.payload]!;
  }

  MailNotification forCar({bool replyAll = false, bool invitation = false}) =>
      MailNotification.forMessage(
        message,
        invitation: invitation,
        car: CarForm.forMessage(
          message,
          account,
          body: body,
          replyAll: replyAll,
        ),
      );

  List<AndroidNotificationAction> marked(
    AndroidNotificationDetails details,
    SemanticAction as,
  ) =>
      [
        for (final a in details.actions!)
          if (a.semanticAction == as) a,
      ];

  group('what the car is given of a message', () {
    test('the sender and the account, in the one name Android Auto says',
        () {
      final car = CarForm.forMessage(message, account, body: body);
      expect(car.from, 'Dana Levi to Hadco');
    });

    test('the subject and this message alone, not the thread under it', () {
      final car = CarForm.forMessage(message, account, body: body);
      expect(car.parts, ['Re: Lunch\n\nNoon it is.']);
    });

    test('the few words the list has, where the body could not be had', () {
      final car = CarForm.forMessage(message, account);
      expect(car.parts, ['Re: Lunch\n\nNoon it is.']);
    });
  });

  group('in the car, new mail is a conversation', () {
    test('in the messaging style, from one person named for the sender and '
        'the account, saying the message in order', () async {
      const long = CarForm(
        from: 'Dana Levi to Hadco',
        parts: ['Re: Lunch\n\nFirst part.', 'Second part.'],
      );
      final details = await posted(
        MailNotification.forMessage(message, car: long),
      );

      final style = details.styleInformation;
      expect(style, isA<MessagingStyleInformation>());
      style as MessagingStyleInformation;
      expect(style.person.name, isNotEmpty, reason: 'Android refuses none');
      expect(style.messages!.map((m) => m.text),
          ['Re: Lunch\n\nFirst part.', 'Second part.']);
      // A millisecond apart, so Android, which sorts them by time, keeps
      // the parts in order.
      expect(style.messages!.map((m) => m.timestamp), [
        message.date,
        message.date.add(const Duration(milliseconds: 1)),
      ]);
      for (final m in style.messages!) {
        expect(m.person!.name, 'Dana Levi to Hadco');
        expect(m.text.length, lessThanOrEqualTo(carPartLength));
      }
      // One person writing to you: not a group, and so no title, which
      // Android Auto would say in place of the sender.
      expect(style.groupConversation, isFalse);
      expect(style.conversationTitle, isNull);
    });

    test('a message, as a text is, with the account under the sender',
        () async {
      final details = await posted(forCar());
      expect(details.category, AndroidNotificationCategory.message);
      expect(details.subText, 'Hadco');
    });

    test('with one reply for Android Auto: it takes text, opens nothing, '
        'and goes to the sender', () async {
      final details = await posted(forCar());

      final reply = marked(details, SemanticAction.reply);
      expect(reply, hasLength(1), reason: 'two, and the car takes either');
      expect(reply.single.id, NotificationActions.replyId);
      expect(reply.single.inputs, hasLength(1));
      expect(reply.single.inputs.single.allowFreeFormInput, isTrue);
      expect(reply.single.showsUserInterface, isFalse);
      expect(reply.single.allowGeneratedReplies, isFalse,
          reason: 'a suggested "OK" under a conversation would be an '
              'e-mail sent at a touch');
    });

    test('or to everyone, where Settings says so', () async {
      final details = await posted(forCar(replyAll: true));

      final reply = marked(details, SemanticAction.reply);
      expect(reply, hasLength(1));
      expect(reply.single.id, NotificationActions.replyAllId);
      expect(reply.single.inputs, hasLength(1));
      expect(reply.single.showsUserInterface, isFalse);
    });

    test('with a mark as read it can press: opens nothing, takes nothing, '
        'and is not a fourth button on the phone', () async {
      final details = await posted(forCar());

      final read = marked(details, SemanticAction.markAsRead);
      expect(read, hasLength(1));
      expect(read.single.id, NotificationActions.readId);
      expect(read.single.showsUserInterface, isFalse);
      expect(read.single.inputs, isEmpty);
      expect(read.single.invisible, isTrue);
      expect(read.single.cancelNotification, isTrue,
          reason: 'heard, it leaves the phone too');
      expect(NotificationActions.isKnown(read.single.id), isTrue,
          reason: 'or the press is dropped where it arrives');
    });

    test("the phone's own buttons are the ones it has anywhere", () async {
      final inCar = await posted(forCar());
      final seen = [
        for (final a in inCar.actions!)
          if (!a.invisible) (a.id, a.title),
      ];
      expect(seen, [
        (NotificationActions.replyId, 'Reply'),
        (NotificationActions.replyAllId, 'Reply all'),
        (NotificationActions.deleteId, 'Delete'),
      ]);
    });

    test("an invitation keeps Accept and Decline, and its Reply is the "
        "car's whatever Settings says", () async {
      final details = await posted(forCar(replyAll: true, invitation: true));
      expect([
        for (final a in details.actions!)
          if (!a.invisible) a.id,
      ], [
        NotificationActions.acceptId,
        NotificationActions.declineId,
        NotificationActions.replyId,
      ]);
      expect(marked(details, SemanticAction.reply).single.id,
          NotificationActions.replyId);
      expect(marked(details, SemanticAction.markAsRead), hasLength(1));
    });

    test('still one of its account, under its message id', () async {
      final details = await posted(forCar());
      expect(details.groupKey, 'mailtree.account.a');
      expect(details.tag, message.id);
      expect(details.channelId, AndroidMailNotifier.channelId);
    });
  });

  group('a phone that will not post the car\'s form', () {
    test('is given the message again in its own, and the rest of the batch '
        'goes up', () async {
      plugin.refusesConversations = true;
      final second = MailNotification(
        id: 99,
        title: 'Avi',
        body: 'Hello',
        payload: 'a:INBOX#8',
        when: message.date,
      );
      await notifier.showNewMail(
        account: account,
        folder: inbox,
        notifications: [forCar(), second],
      );

      final details = plugin.shown[message.id]!;
      expect(details.styleInformation, isA<BigTextStyleInformation>());
      expect(details.category, AndroidNotificationCategory.email);
      expect(details.subText, isNull);
      expect([for (final a in details.actions!) a.id], [
        NotificationActions.replyId,
        NotificationActions.replyAllId,
        NotificationActions.deleteId,
      ]);
      expect(plugin.shown, contains('a:INBOX#8'));
      expect(plugin.tried.where((t) => t == message.id), hasLength(2),
          reason: 'the car\'s form first');
    });

    test('and one that will not post the phone\'s either says so, as it '
        'always did', () async {
      plugin.refusesMessages = true;
      await expectLater(
        notifier.showNewMail(
          account: account,
          folder: inbox,
          notifications: [forCar()],
        ),
        throwsStateError,
      );
      expect(plugin.tried, [message.id, message.id],
          reason: 'both forms, and nothing after');
    });
  });

  group('a reply that did not go', () {
    const spoken = PendingAction(
      actionId: NotificationActions.replyId,
      messageId: 'a:INBOX#7',
      typed: 'Noon is fine.',
    );

    Future<AndroidNotificationDetails?> reported(
      ActionOutcome outcome,
      PendingAction action, {
      required bool car,
    }) async {
      await reportOutcome(
        outcome,
        action,
        plugin: plugin,
        inCar: () async => car,
      );
      return plugin.shown[null];
    }

    test('is said in the car as a conversation Android Auto reads out, '
        'with a mark as read that only takes it down', () async {
      final details =
          (await reported(ActionOutcome.notKept, spoken, car: true))!;

      final style = details.styleInformation;
      expect(style, isA<MessagingStyleInformation>());
      style as MessagingStyleInformation;
      expect(style.messages!.single.person!.name, 'MyEmail');
      expect(style.messages!.single.text,
          contains(ActionOutcome.notKept.message!));
      expect(style.messages!.single.text, contains('Noon is fine.'),
          reason: 'the words are nowhere else');
      expect(details.category, AndroidNotificationCategory.message);
      final read = details.actions!.single;
      expect(read.id, NotificationActions.heardId);
      expect(read.semanticAction, SemanticAction.markAsRead);
      expect(read.showsUserInterface, isFalse);
      expect(read.cancelNotification, isTrue);
      expect(read.invisible, isTrue);
      expect(read.inputs, isEmpty);
      expect(NotificationActions.isKnown(NotificationActions.heardId),
          isFalse,
          reason: 'pressed, it is queued as nothing and does nothing');
    });

    test('is said on the phone as it always was', () async {
      final details =
          (await reported(ActionOutcome.notKept, spoken, car: false))!;
      final style = details.styleInformation;
      expect(style, isA<BigTextStyleInformation>());
      expect((style as BigTextStyleInformation).bigText,
          contains('Noon is fine.'));
      expect(details.category, AndroidNotificationCategory.email);
      expect(details.actions, isNull);
    });

    test('that arrived with no words is said in the car, and only there',
        () async {
      const wordless = PendingAction(
        actionId: NotificationActions.replyId,
        messageId: 'a:INBOX#7',
      );
      expect(
        await reported(ActionOutcome.nothingTyped, wordless, car: false),
        isNull,
      );
      final details =
          (await reported(ActionOutcome.nothingTyped, wordless, car: true))!;
      final style = details.styleInformation as MessagingStyleInformation;
      expect(style.messages!.single.text, replyWithNoWords);
    });

    test('a press that went says nothing, in the car or out', () async {
      for (final car in [true, false]) {
        expect(await reported(ActionOutcome.sent, spoken, car: car), isNull);
        expect(
          await reported(
            ActionOutcome.markedRead,
            const PendingAction(
              actionId: NotificationActions.readId,
              messageId: 'a:INBOX#7',
            ),
            car: car,
          ),
          isNull,
        );
      }
    });

    test('long words go in parts Android does not cut', () async {
      final long = PendingAction(
        actionId: NotificationActions.replyId,
        messageId: 'a:INBOX#7',
        typed: List.filled(400, 'word').join(' '),
      );
      final details =
          (await reported(ActionOutcome.notKept, long, car: true))!;
      final style = details.styleInformation as MessagingStyleInformation;
      expect(style.messages!.length, greaterThan(1));
      for (final m in style.messages!) {
        expect(m.text.length, lessThanOrEqualTo(carPartLength));
      }
    });

    test('is said the old way where the phone will not post the car\'s',
        () async {
      plugin.refusesConversations = true;
      final details =
          (await reported(ActionOutcome.notKept, spoken, car: true))!;
      expect(details.styleInformation, isA<BigTextStyleInformation>());
    });

    test('and where the car cannot be asked about', () async {
      await reportOutcome(
        ActionOutcome.notKept,
        spoken,
        plugin: plugin,
        inCar: () async => throw StateError('no'),
      );
      expect(plugin.shown[null]!.styleInformation,
          isA<BigTextStyleInformation>());
    });
  });

  group('anywhere else, new mail is as it was', () {
    test('big text, e-mail, the three buttons, and nothing for the car',
        () async {
      final details = await posted(MailNotification.forMessage(message));

      final style = details.styleInformation;
      expect(style, isA<BigTextStyleInformation>());
      style as BigTextStyleInformation;
      expect(style.bigText, 'Re: Lunch\n${message.preview}');
      expect(style.contentTitle, 'Dana Levi');
      expect(style.summaryText, 'Hadco');
      expect(details.category, AndroidNotificationCategory.email);
      expect(details.subText, isNull);
      expect([
        for (final a in details.actions!) (a.id, a.semanticAction, a.invisible),
      ], [
        (NotificationActions.replyId, SemanticAction.reply, false),
        (NotificationActions.replyAllId, SemanticAction.reply, false),
        (NotificationActions.deleteId, SemanticAction.delete, false),
      ]);
    });
  });

  group('whether the phone is in a car', () {
    AndroidMailNotifier asking(Future<bool?> Function() answer) =>
        AndroidMailNotifier(plugin: plugin, carConnected: answer);

    test('is what Android says', () async {
      expect(await asking(() async => true).inCar(), isTrue);
      expect(await asking(() async => false).inCar(), isFalse);
    });

    test('is no where Android cannot say, and nothing is thrown', () async {
      expect(await asking(() async => null).inCar(), isFalse);
      expect(
        await asking(() async => throw MissingPluginException()).inCar(),
        isFalse,
      );
      expect(
        await asking(() async => throw PlatformException(code: 'x')).inCar(),
        isFalse,
      );
    });

    test('is no where Android does not answer in time', () async {
      final never = Completer<bool?>();
      final watch = Stopwatch()..start();
      expect(await asking(() => never.future).inCar(), isFalse);
      expect(watch.elapsed,
          lessThan(AndroidMailNotifier.carAnswerWithin * 2));
    });
  });

  // What no Dart test can run: Android Auto looks at an app's
  // notifications only if its manifest says they are meant for the car.
  group('the app says it is for Android Auto', () {
    test('in its manifest, inside the application', () {
      final manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      final application = manifest.substring(
        manifest.indexOf('<application'),
        manifest.indexOf('</application>'),
      );
      expect(
        RegExp(r'<meta-data\s+'
                r'android:name="com\.google\.android\.gms\.car\.application"\s+'
                r'android:resource="@xml/automotive_app_desc"\s*/>')
            .hasMatch(application),
        isTrue,
      );
    });

    test('and offers it notifications, and nothing else', () {
      final desc =
          File('android/app/src/main/res/xml/automotive_app_desc.xml')
              .readAsStringSync();
      final uses = RegExp(r'<uses\s+name="(\w+)"\s*/>')
          .allMatches(desc)
          .map((m) => m.group(1))
          .toList();
      expect(uses, ['notification']);
      expect(desc, contains('<automotiveApp>'));
    });
  });
}

/// Android's side, reduced to keeping what it was asked to show.
class _Plugin implements FlutterLocalNotificationsPlugin {
  /// The details of what was shown, by tag: a message's is its id.
  final Map<String?, AndroidNotificationDetails> shown = {};

  /// The tag of each thing asked to be shown, shown or not.
  final List<String?> tried = [];

  /// A phone whose Android throws at a conversation.
  bool refusesConversations = false;

  /// And one that throws at any message's row, though not at the summary
  /// over them.
  bool refusesMessages = false;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
        onDidReceiveBackgroundNotificationResponse,
  }) async =>
      true;

  @override
  Future<NotificationAppLaunchDetails?> getNotificationAppLaunchDetails() async =>
      null;

  @override
  T? resolvePlatformSpecificImplementation<
      T extends FlutterLocalNotificationsPlatform>() => null;

  @override
  Future<void> show({
    required int id,
    String? title,
    String? body,
    NotificationDetails? notificationDetails,
    String? payload,
  }) async {
    final android = notificationDetails!.android!;
    tried.add(android.tag);
    if ((refusesMessages && android.tag != null) ||
        (refusesConversations &&
            android.styleInformation is MessagingStyleInformation)) {
      throw StateError('not shown');
    }
    shown[android.tag] = android;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

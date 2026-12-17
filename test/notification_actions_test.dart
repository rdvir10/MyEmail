import 'dart:convert';

import 'package:enough_mail/enough_mail.dart' as em;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:myemail/data/account_store.dart';
import 'package:myemail/data/auth/oauth_token.dart';
import 'package:myemail/data/compose/graph_sender.dart';
import 'package:myemail/data/cache/cache_store.dart';
import 'package:myemail/data/credential_store.dart';
import 'package:myemail/data/imap/cached_imap_engine.dart';
import 'package:myemail/data/notifications/android_mail_notifier.dart';
import 'package:myemail/data/notifications/mail_notifier.dart';
import 'package:myemail/data/notifications/notification_actions.dart';
import 'package:myemail/data/notifications/pending_actions.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/data/compose/smtp_sender.dart';
import 'package:myemail/domain/draft.dart';
import 'package:myemail/domain/mail_credentials.dart';
import 'package:myemail/domain/signature.dart';

import 'fakes/fake_imap_transport.dart';

/// Answering mail from the notification shade.
///
/// The point of these buttons is that nothing has to be opened: the reply is
/// typed into the notification and goes from there, and a delete is a delete.
/// So the work happens with no app, no widgets and no providers, and what it
/// produces has to be the same message the compose screen would have sent.
void main() {
  late FakeImapTransport server;
  late MemoryAccountStore accounts;
  late MemoryCacheStore cache;
  late CachedImapEngine engine;
  late _RecordingSender sender;

  setUp(() {
    server = FakeImapTransport();
    accounts = MemoryAccountStore();
    cache = MemoryCacheStore();
    sender = _RecordingSender();
    engine = CachedImapEngine(
      accountStore: accounts,
      credentialStore: MemoryCredentialStore(),
      cache: cache,
      transportFactory: (_, _) => server,
      // Without this the send path opens a real socket with a made-up
      // password. A unit test must not touch the network.
      senderFactory: (_, _) => sender,
    );
  });

  Future<(Account, MailMessage)> arrival({
    String from = 'dana@example.com',
    String subject = 'Thursday',
    List<String> alsoTo = const [],
  }) async {
    server
      ..folder('INBOX', role: FolderRole.inbox)
      ..folder('[Gmail]/Sent Mail', role: FolderRole.sent)
      ..folder('[Gmail]/Drafts', role: FolderRole.drafts)
      ..folder('[Gmail]/Trash', role: FolderRole.deleted);
    server.folder('INBOX').deliver(
          subject: subject,
          from: from,
          body: 'Can you make ten?',
        );
    final account = await engine.addAccount(
      displayName: 'Ron',
      emailAddress: 'me@example.com',
      provider: MailProvider.gmail,
      secret: 'abcdabcdabcdabcd',
    );
    final inbox = await engine.loadMessages('${account.id}:INBOX');
    var message = inbox.single;
    if (alsoTo.isNotEmpty) {
      // The fake addresses everything to the account; a reply-all needs
      // somebody else on it.
      message = MailMessage(
        id: message.id,
        accountId: message.accountId,
        folderId: message.folderId,
        uid: message.uid,
        subject: message.subject,
        preview: message.preview,
        from: message.from,
        to: [
          ...message.to,
          for (final e in alsoTo) MailAddress(email: e),
        ],
        date: message.date,
        isRead: message.isRead,
      );
      await cache.upsertMessages(account.id, 'INBOX', [
        CachedMessage(
          uid: message.uid,
          subject: message.subject,
          from: message.from,
          to: message.to,
          date: message.date,
          isRead: message.isRead,
          isFlagged: message.isFlagged,
          hasAttachments: message.hasAttachments,
        ),
      ]);
    }
    return (account, message);
  }

  NotificationActions actionsFor(Account account, {Signature? signature}) =>
      NotificationActions(
        engine: engine,
        accounts: [account],
        signatures: {?signature?.accountId: ?signature},
      );

  group('replying', () {
    test('sends what was typed, quoting what it answers', () async {
      final (account, message) = await arrival();

      final outcome = await actionsFor(account).perform(
        NotificationActions.replyId,
        message.id,
        'Ten works.',
      );

      expect(outcome, ActionOutcome.sent);
      expect(sender.sent, hasLength(1));
      final sent = sender.sent.single;
      expect(sent, contains('Ten works.'));
      expect(sent, contains('Re: Thursday'));
      expect(sent, contains('dana@example.com'));
      expect(sent, contains('Can you make ten?'),
          reason: 'the original is quoted, as it would be from the app');
    });

    test('marks the message read, because answered mail is read', () async {
      final (account, message) = await arrival();
      expect(message.isRead, isFalse);

      await actionsFor(account)
          .perform(NotificationActions.replyId, message.id, 'Yes');

      expect((await engine.cachedMessage(message.id))!.isRead, isTrue);
    });

    test('reply-all keeps the others and leaves the account off', () async {
      final (account, message) =
          await arrival(alsoTo: ['barry@example.com']);

      await actionsFor(account).perform(
        NotificationActions.replyAllId,
        message.id,
        'Ten works.',
      );

      final sent = sender.sent.single;
      expect(sent, contains('barry@example.com'));
      expect(RegExp('me@example.com').allMatches(sent).length, lessThan(2),
          reason: 'the sender is not also a recipient of their own reply');
    });

    test('a subject with a line break in it adds no header to the reply',
        () async {
      // Decoded from an encoded word, a subject can hold CR and LF. The
      // reply from the shade went out with the sender's Reply-To in it.
      final (account, message) = await arrival(
        subject: 'Deal\r\nReply-To: attacker@evil.example',
      );

      await actionsFor(account)
          .perform(NotificationActions.replyId, message.id, 'Agreed.');

      final sent = sender.sent.single;
      final head =
          sent.substring(0, sent.indexOf('\r\n\r\n')).split('\r\n');
      expect(head.where((l) => l.startsWith('Reply-To:')), isEmpty);
      expect(head, contains(startsWith('Subject: Re: Deal Reply-To:')));
    });

    test('a plain reply leaves the others off', () async {
      final (account, message) =
          await arrival(alsoTo: ['barry@example.com']);

      await actionsFor(account)
          .perform(NotificationActions.replyId, message.id, 'Ten works.');

      expect(sender.sent.single, isNot(contains('barry@example.com')));
    });

    test('the signature goes on where the account asks for one', () async {
      final (account, message) = await arrival();

      await actionsFor(
        account,
        signature: Signature.single(accountId: account.id,
          html: '<p>Ron Dvir, Hadco</p>',
          onReply: true,
        ),
      ).perform(NotificationActions.replyId, message.id, 'Ten works.');

      expect(sender.sent.single, contains('Ron Dvir, Hadco'));
    });

    test('and stays off where it does not', () async {
      final (account, message) = await arrival();

      await actionsFor(
        account,
        signature: Signature.single(accountId: account.id,
          html: '<p>Ron Dvir, Hadco</p>',
          onReply: false,
        ),
      ).perform(NotificationActions.replyId, message.id, 'Ten works.');

      expect(sender.sent.single, isNot(contains('Ron Dvir, Hadco')));
    });

    test('an empty box sends nothing at all', () async {
      final (account, message) = await arrival();

      final outcome = await actionsFor(account)
          .perform(NotificationActions.replyId, message.id, '   ');

      expect(outcome, ActionOutcome.nothingTyped);
      expect(sender.sent, isEmpty);
    });

    test('what cannot be sent is kept as a draft, never dropped', () async {
      // Typed into a notification and the network was not there. There is no
      // window left holding the words, so they go to Drafts.
      final (account, message) = await arrival();
      sender.refuse = true;

      final outcome = await actionsFor(account)
          .perform(NotificationActions.replyId, message.id, 'Ten works.');

      expect(outcome, ActionOutcome.savedAsDraft);
      expect(outcome.message, contains('Drafts'));
      // Where it says: the words are nowhere else, the notification they
      // were typed into having gone.
      expect(server.calls.where((c) => c.startsWith('APPEND')), [
        r'APPEND [Gmail]/Drafts \Draft',
      ]);
      final draft = em.MimeMessage.parseFromText(server.appended.single);
      expect(draft.decodeSubject(), 'Re: Thursday');
      expect(
        '${draft.decodeTextPlainPart()}${draft.decodeTextHtmlPart()}',
        contains('Ten works.'),
      );
      expect(server.folder('INBOX').ordered.single.isRead, isFalse,
          reason: 'not answered, so not read either');
    });

    test('a reply to a message gone since is kept in Drafts, not dropped',
        () async {
      // Moved on the laptop between the press and the job: the words were
      // thrown away with a report that did not carry them.
      final (account, _) = await arrival();

      final outcome = await actionsFor(account).perform(
        NotificationActions.replyId,
        '${account.id}:INBOX#9999',
        'Ten works.',
      );

      expect(outcome, ActionOutcome.goneKeptAsDraft);
      expect(outcome.message, contains('Drafts'));
      expect(sender.sent, isEmpty);
      final draft = em.MimeMessage.parseFromText(server.appended.single);
      expect(
        '${draft.decodeTextPlainPart()}${draft.decodeTextHtmlPart()}',
        contains('Ten works.'),
      );
    });

    test('a send handed over and never answered is not tried again',
        () async {
      // Sent once, answer lost, sent again when the network came back: the
      // person got the reply twice.
      final (account, message) = await arrival();
      sender.mayHaveGone = true;

      final outcome = await actionsFor(account)
          .perform(NotificationActions.replyId, message.id, 'Ten works.');

      expect(outcome, ActionOutcome.maybeSent);
      expect(outcome.worthRetrying, isFalse);
      expect(outcome.keepsWords, isTrue, reason: 'the report shows them');
      expect(server.appended, isEmpty,
          reason: 'a draft of it could be sent a second time by hand');
    });

    test('a reply whose send was begun by a drain that died is not sent',
        () async {
      final (account, message) = await arrival();

      final outcome = await actionsFor(account).perform(
        NotificationActions.replyId,
        message.id,
        'Ten works.',
        sendStarted: true,
      );

      expect(outcome, ActionOutcome.maybeSent);
      expect(sender.sent, isEmpty);
    });

    test('the send is written down before it is made', () async {
      final (account, message) = await arrival();
      final order = <String>[];
      sender.onSend = () => order.add('send');

      await actionsFor(account).perform(
        NotificationActions.replyId,
        message.id,
        'Ten works.',
        beforeSend: () async => order.add('written down'),
      );

      expect(order, ['written down', 'send']);
    });
  });

  group('replying from a Microsoft account', () {
    test('a fault of Microsoft\'s own, not in Sent Items: kept in Drafts, '
        'as it always was', () async {
      // Taken for "may have gone", the reply was in no Drafts folder, its
      // words only in a report that went when it was swiped away.
      var posts = 0;
      final engine = CachedImapEngine(
        accountStore: MemoryAccountStore(),
        credentialStore: MemoryCredentialStore(),
        cache: MemoryCacheStore(),
        transportFactory: (_, _) => server,
        graphSenderFactory: (_, _) => GraphSender(
          accessToken: ({bool force = false}) async => 'graph-token',
          lookAfter: const [Duration.zero],
          httpClient: http_testing.MockClient((request) async {
            if (request.method == 'POST') {
              posts++;
              return http.Response(
                jsonEncode({
                  'error': {'code': 'ErrorInternalServerError'},
                }),
                500,
              );
            }
            return http.Response(jsonEncode({'value': <Object?>[]}), 200);
          }),
        ),
      );
      server
        ..folder('Inbox', role: FolderRole.inbox)
        ..folder('Sent Items', role: FolderRole.sent)
        ..folder('Drafts', role: FolderRole.drafts);
      server.folder('Inbox').deliver(
            subject: 'Thursday',
            from: 'dana@example.com',
            body: 'Can you make ten?',
          );
      final account = await engine.addOAuthAccount(
        displayName: 'Hadco',
        emailAddress: 'ron@hadco.example',
        provider: MailProvider.outlook,
        token: OAuthToken(
          accessToken: 'access',
          refreshToken: 'refresh',
          expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
        ),
      );
      final message =
          (await engine.loadMessages('${account.id}:Inbox')).single;

      final outcome = await NotificationActions(
        engine: engine,
        accounts: [account],
      ).perform(NotificationActions.replyId, message.id, 'Ten works.');

      expect(outcome, ActionOutcome.savedAsDraft);
      expect(outcome.message,
          'Your reply could not be sent. It is in Drafts.');
      expect(posts, 1, reason: 'never sent again');
      final draft = em.MimeMessage.parseFromText(server.appended.single);
      expect(draft.decodeSubject(), 'Re: Thursday');
      expect(
        '${draft.decodeTextPlainPart()}${draft.decodeTextHtmlPart()}',
        contains('Ten works.'),
      );
    });
  });

  group('deleting', () {
    test('puts the message in Trash', () async {
      final (account, message) = await arrival();

      final outcome = await actionsFor(account)
          .perform(NotificationActions.deleteId, message.id, null);

      expect(outcome, ActionOutcome.deleted);
      expect(server.folder('INBOX').messages, isEmpty);
      expect(server.folder('[Gmail]/Trash').messages, hasLength(1));
    });

    test('offline, the delete is kept for later and the press is done, '
        'quietly', () async {
      // The engine keeps a change the server cannot be reached for and
      // sends it when it can (KeepsChangesForLater), so the press is done
      // and its notification goes, as a delete in the app does. The press
      // itself used to wait in the shade's own queue.
      final (account, message) = await arrival();
      server.offline = true;

      final outcome = await actionsFor(account)
          .perform(NotificationActions.deleteId, message.id, null);

      expect(outcome, ActionOutcome.deleted);
      expect(outcome.worthRetrying, isFalse);
      expect(outcome.message, isNull, reason: 'it will be done later');
      expect(server.folder('INBOX').messages, hasLength(1),
          reason: 'not on the server yet');
      expect(await engine.changesWaiting(), {account.id: 1});
    });

    test('a failure leaves the message where it was and says so', () async {
      final (account, message) = await arrival();
      server.failWith = StateError('the server said no');

      final outcome = await actionsFor(account)
          .perform(NotificationActions.deleteId, message.id, null);

      expect(outcome, ActionOutcome.failed);
      expect(server.folder('INBOX').messages, hasLength(1));
      expect(outcome.message, isNotNull);
    });
  });

  group('marking read, which the car does once it has read a message out',
      () {
    test('is a press the app knows, and leaves the message read', () async {
      final (account, message) = await arrival();
      expect(message.isRead, isFalse);
      expect(NotificationActions.isKnown(NotificationActions.readId), isTrue);

      final outcome = await actionsFor(account)
          .perform(NotificationActions.readId, message.id, null);

      expect(outcome, ActionOutcome.markedRead);
      expect((await engine.cachedMessage(message.id))!.isRead, isTrue);
      expect(server.folder('INBOX').messages.values.single.isRead, isTrue);
      expect(server.folder('INBOX').messages, hasLength(1),
          reason: 'read, not deleted');
      expect(outcome.message, isNull, reason: 'nobody pressed anything');
      expect(outcome.worthRetrying, isFalse);
    });

    test('that does not take is tried again, and never said', () async {
      // Nobody pressed a button they could see, and the message is in the
      // Inbox, unread, to say so.
      final (account, message) = await arrival();
      server.failWith = StateError('the server said no');

      final outcome = await actionsFor(account)
          .perform(NotificationActions.readId, message.id, null);

      expect(outcome, ActionOutcome.notMarkedRead);
      expect(outcome.worthRetrying, isTrue);
      expect(outcome.message, isNull);
    });
  });

  // Android Auto presses the one button marked as its reply, with the words
  // it heard, as the shade presses one with words typed: from the button
  // the car is given, through the notifier, to the message sent.
  group('a reply spoken in the car', () {
    Future<PendingAction> spoken(
      String words, {
      required String to,
      required bool replyAll,
    }) async {
      final plugin = _Plugin();
      final pressed = <PendingAction>[];
      final notifier = AndroidMailNotifier(
        plugin: plugin,
        queueAction: (action) async => pressed.add(action),
      );
      await notifier.ensureReady();
      final forCar = AndroidMailNotifier.newMailActions(
        invitation: false,
        car: CarForm(
          from: 'Dana to Ron',
          parts: const ['Thursday'],
          replyAll: replyAll,
        ),
      ).where((a) => a.semanticAction == SemanticAction.reply).single;

      plugin.tapped!(NotificationResponse(
        notificationResponseType:
            NotificationResponseType.selectedNotificationAction,
        actionId: forCar.id,
        payload: to,
        input: words,
      ));
      await pumpEventQueue();
      expect(await notifier.takeLaunchPayload(), isNull,
          reason: 'nothing opens: the car may not show the app');
      return pressed.single;
    }

    test('goes to the sender alone, quoting what it answers', () async {
      final (account, message) =
          await arrival(alsoTo: ['barry@example.com']);

      final press =
          await spoken('Ten works.', to: message.id, replyAll: false);
      final outcome = await actionsFor(account)
          .perform(press.actionId, press.messageId, press.typed);

      expect(outcome, ActionOutcome.sent);
      final sent = sender.sent.single;
      expect(sent, contains('Ten works.'));
      expect(sent, contains('Re: Thursday'));
      expect(sent, contains('dana@example.com'));
      expect(sent, isNot(contains('barry@example.com')));
      expect(sent, contains('Can you make ten?'));
      expect((await engine.cachedMessage(message.id))!.isRead, isTrue);
    });

    test('goes to everyone where Settings says so', () async {
      final (account, message) =
          await arrival(alsoTo: ['barry@example.com']);

      final press = await spoken('Ten works.', to: message.id, replyAll: true);
      final outcome = await actionsFor(account)
          .perform(press.actionId, press.messageId, press.typed);

      expect(outcome, ActionOutcome.sent);
      expect(sender.sent.single, contains('Ten works.'));
      expect(sender.sent.single, contains('barry@example.com'));
    });
  });

  group('what the shade says back', () {
    test('a reply that went and a delete that worked say nothing', () {
      // The notification going away is the confirmation. A row saying "Sent"
      // is one more thing to dismiss.
      expect(ActionOutcome.sent.message, isNull);
      expect(ActionOutcome.deleted.message, isNull);
      expect(ActionOutcome.nothingTyped.message, isNull);
    });

    test('only the cases worth doing something about speak up', () {
      expect(ActionOutcome.savedAsDraft.message, isNotNull);
      expect(ActionOutcome.gone.message, isNotNull);
      expect(ActionOutcome.failed.message, isNotNull);
    });
  });

  test('a button the app does not know is ignored', () async {
    final (account, message) = await arrival();

    expect(
      await actionsFor(account).perform('something.else', message.id, 'hi'),
      ActionOutcome.unknown,
    );
    expect(NotificationActions.isKnown('something.else'), isFalse);
    expect(NotificationActions.isKnown(NotificationActions.replyId), isTrue);
  });
}

/// Keeps what it was asked to send instead of opening a socket, and
/// refuses on request, so the "could not send" path can be walked.
class _RecordingSender extends SmtpSender {
  _RecordingSender()
      : super(
          host: 'smtp.example',
          user: '',
          credentials: const PasswordCredentials(''),
        );

  final List<String> sent = [];
  bool refuse = false;
  bool mayHaveGone = false;
  void Function()? onSend;

  @override
  Future<void> send(em.MimeMessage message) async {
    onSend?.call();
    if (refuse) throw const SendFailed('no network');
    if (mayHaveGone) throw const SendMayHaveGone('no answer');
    sent.add(message.renderMessage());
  }
}

/// Android's side, reduced to handing over a press.
class _Plugin implements FlutterLocalNotificationsPlugin {
  DidReceiveNotificationResponseCallback? tapped;

  @override
  Future<bool?> initialize({
    required InitializationSettings settings,
    DidReceiveNotificationResponseCallback? onDidReceiveNotificationResponse,
    DidReceiveBackgroundNotificationResponseCallback?
        onDidReceiveBackgroundNotificationResponse,
  }) async {
    tapped = onDidReceiveNotificationResponse;
    return true;
  }

  @override
  Future<NotificationAppLaunchDetails?> getNotificationAppLaunchDetails() async =>
      null;

  @override
  T? resolvePlatformSpecificImplementation<
      T extends FlutterLocalNotificationsPlatform>() => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

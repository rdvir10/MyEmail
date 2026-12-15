import 'dart:async';
import 'dart:io' show SocketException;

import 'package:enough_mail/enough_mail.dart' as em;
// ignore: implementation_imports
import 'package:enough_mail/src/private/smtp/smtp_command.dart';
// ignore: implementation_imports
import 'package:enough_mail/src/private/util/client_base.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/data/account_store.dart';
import 'package:myemail/data/cache/cache_store.dart';
import 'package:myemail/data/compose/send_timing.dart';
import 'package:myemail/data/compose/smtp_sender.dart';
import 'package:myemail/data/credential_store.dart';
import 'package:myemail/data/imap/cached_imap_engine.dart';
import 'package:myemail/data/sample/sample_mail_engine.dart';
import 'package:myemail/data/ui_state_store.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/draft.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:myemail/domain/mail_credentials.dart';
import 'package:myemail/domain/mail_folder.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/domain/message_move.dart';
import 'package:myemail/domain/quick_step.dart';
import 'package:myemail/state/compose_providers.dart' show sendWith;
import 'package:myemail/state/held_sends.dart';
import 'package:myemail/state/message_providers.dart';
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/common/problem_view.dart';
import 'package:myemail/ui/compose/compose_screen.dart';
import 'package:myemail/ui/quick_steps/apply_quick_step.dart';

import 'fakes/fake_imap_transport.dart';
import 'fakes/fake_webview.dart';
import 'helpers/send_at_once.dart';

/// Sending as fast as the server allows: "Message sent" as soon as the
/// server has the message, and what follows it (the copy in Drafts taken
/// out, the marks, the folders read again) done after, all of it. Ron saw
/// sends take five to ten seconds, most of it that tidying up, which on
/// Gmail waits its turn on the one IMAP connection behind a sync.
void main() {
  setUp(FakeWebViewPlatform.install);

  const dana = MailAddress(email: 'dana@example.com');

  const draft = Draft(
    accountId: 'acct-personal',
    kind: ComposeKind.newMessage,
    to: [dana],
    subject: 'Numbers',
    htmlBody: '<p>Thursday.</p>',
  );

  Future<void> open(
    WidgetTester tester,
    _Gated engine, {
    required MemoryUiStateStore settings,
  }) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailEngineProvider.overrideWithValue(engine),
          uiStateStoreProvider.overrideWithValue(settings),
        ],
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<bool>(
                      builder: (_) => const ComposeScreen(draft: draft),
                    ),
                  ),
                  child: const Text('open compose'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open compose'));
    await tester.pumpAndSettle();
  }

  Future<void> send(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
  }

  group('Undo Send off', () {
    testWidgets(
        '"Message sent", and the window gone, as soon as the server has it, '
        'before what follows is done', (tester) async {
      // The window stayed on its spinner through the copy in Drafts taken
      // out, the marks and the folders read again: seconds on Gmail.
      final engine = _Gated()..afterAccepted = Completer();
      await open(tester, engine, settings: sendAtOnce());
      await send(tester);

      expect(engine.sent, hasLength(1));
      expect(engine.followUpsDone, isFalse, reason: 'still going');
      expect(find.byType(ComposeScreen), findsNothing);
      expect(find.text('Message sent'), findsOneWidget);

      engine.afterAccepted!.complete();
      await tester.pumpAndSettle();
      expect(engine.followUpsDone, isTrue);
    });

    testWidgets(
        'what follows still all happens, the window having gone: the '
        'folders read again after the tidying up', (tester) async {
      // Through the window's own ref, the refresh after was skipped as
      // soon as the window had gone, and with it the counts on the
      // folders.
      final engine = _Gated()..afterAccepted = Completer();
      await open(tester, engine, settings: sendAtOnce());
      final before = engine.folderLoads;
      await send(tester);
      expect(find.byType(ComposeScreen), findsNothing);
      expect(engine.folderLoads, before, reason: 'not before the tidying up');

      engine.afterAccepted!.complete();
      await tester.pumpAndSettle();

      expect(engine.followUpsDone, isTrue);
      expect(engine.folderLoads, greaterThan(before),
          reason: 'the folders read again, once it was all done');
    });

    testWidgets(
        'one that fails still fails as it did: the window stays, saying '
        'why, and nothing says it was sent', (tester) async {
      final engine = _Gated()
        ..beforeAccepted = Completer()
        ..failure = const SendFailed('The server said no.');
      await open(tester, engine, settings: sendAtOnce());
      await tester.tap(find.byTooltip('Send'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(ComposeScreen), findsOneWidget, reason: 'sending');

      engine.beforeAccepted!.complete();
      await tester.pumpAndSettle();

      expect(find.byType(ComposeScreen), findsOneWidget);
      expect(find.byType(ProblemView), findsOneWidget);
      expect(find.text('The server said no.'), findsOneWidget);
      expect(find.text('Message sent'), findsNothing);
      expect(engine.sent, isEmpty);
    });
  });

  group('Undo Send on', () {
    MemoryUiStateStore fiveSeconds() => MemoryUiStateStore();

    Future<void> holdOver(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }

    testWidgets(
        'past the hold, the bar says it is sending, with no Undo, until '
        'the server has it, then that it was sent', (tester) async {
      // The bar with Undo went with the hold, and nothing was said until
      // "Message sent": a blank as long as the send took.
      final engine = _Gated()
        ..beforeAccepted = Completer()
        ..afterAccepted = Completer();
      await open(tester, engine, settings: fiveSeconds());
      await send(tester);
      expect(find.text('Sending…'), findsOneWidget);
      expect(find.text('Undo'), findsOneWidget);

      await holdOver(tester);
      expect(find.text('Sending…'), findsOneWidget);
      expect(find.text('Undo'), findsNothing, reason: 'too late to take back');
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(find.text('Sending…'), findsOneWidget,
          reason: 'for as long as it takes');

      engine.beforeAccepted!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Message sent'), findsOneWidget);
      expect(find.text('Sending…'), findsNothing);
      expect(engine.followUpsDone, isFalse,
          reason: 'said before the tidying up is done');

      engine.afterAccepted!.complete();
      await tester.pumpAndSettle();
      expect(engine.followUpsDone, isTrue);
    });

    testWidgets(
        'one that fails on its way takes "Sending…" down and opens again, '
        'saying why', (tester) async {
      final engine = _Gated()
        ..beforeAccepted = Completer()
        ..failure = const SendFailed('The server said no.');
      await open(tester, engine, settings: fiveSeconds());
      await send(tester);
      await holdOver(tester);
      expect(find.text('Sending…'), findsOneWidget);

      engine.beforeAccepted!.complete();
      await tester.pumpAndSettle();

      expect(find.text('Sending…'), findsNothing);
      expect(find.text('Message sent'), findsNothing);
      expect(find.byType(ComposeScreen), findsOneWidget);
      expect(find.text('The server said no.'), findsOneWidget);
      expect(engine.sent, isEmpty);
    });

    testWidgets(
        'Undo pressed as the hold ends is too late, and says so rather '
        'than waiting behind "Sending…"', (tester) async {
      final engine = _Gated()..beforeAccepted = Completer();
      await open(tester, engine, settings: fiveSeconds());
      await send(tester);

      // The hold over, the bar with Undo on its way out.
      await tester.pump(const Duration(seconds: 5));
      await tester.tap(find.text('Undo'), warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(find.text('Too late: it has gone.'), findsOneWidget);
      expect(find.byType(ComposeScreen), findsNothing);

      engine.beforeAccepted!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Message sent'), findsOneWidget);
      expect(engine.sent, hasLength(1));
    });
  });

  testWidgets(
      'Reply, then delete deletes the original once the reply has been '
      'followed up, not from under its mark', (tester) async {
    // The window closes as soon as the server has the reply, and the
    // original is marked answered after. Deleted meanwhile, it went to
    // Trash without the arrow.
    final engine = _Gated()..afterAccepted = Completer();
    const inbox = 'acct-personal:INBOX';
    const step = QuickStep(
      id: 'answer',
      name: 'Answer',
      actions: [QuickStepAction(QuickStepActionType.replyDelete)],
    );
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailEngineProvider.overrideWithValue(engine),
          uiStateStoreProvider.overrideWithValue(sendAtOnce()),
        ],
        child: MaterialApp(
          home: Consumer(
            builder: (context, ref, _) {
              final messages = ref.watch(messagesProvider(inbox)).value;
              return Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: messages == null
                        ? null
                        : () => applyQuickStep(
                              context,
                              ref,
                              step: step,
                              message: messages.first,
                              listId: inbox,
                            ),
                    child: const Text('run'),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('run'));
    await tester.pumpAndSettle();
    expect(find.byType(ComposeScreen), findsOneWidget);

    await send(tester);
    expect(engine.sent.single.kind, ComposeKind.reply);
    expect(find.byType(ComposeScreen), findsNothing);
    expect(engine.deleted, isEmpty, reason: 'its mark still on its way');

    engine.afterAccepted!.complete();
    await tester.pumpAndSettle();
    expect(engine.deleted, [engine.sent.single.originalMessageId]);
  });

  group('the log', () {
    /// What [body] says in the log. Put back before the test ends, as a
    /// widget test checks.
    Future<List<String>> logOf(Future<void> Function() body) async {
      final logged = <String>[];
      final wasPrinting = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) =>
          logged.add('$message');
      try {
        await body();
      } finally {
        debugPrint = wasPrinting;
      }
      return logged;
    }

    const refusal = SendFailed('dana@example.com is not a mailbox here.');

    testWidgets('a held message that did not go is said by its type only',
        (tester) async {
      final engine = _Gated()..failure = refusal;
      final container = ProviderContainer(
        overrides: [mailEngineProvider.overrideWithValue(engine)],
      );
      addTearDown(container.dispose);
      final logged = await logOf(() async {
        container
            .read(heldSendsProvider.notifier)
            .hold(draft, const Duration(seconds: 10));
        container.read(heldSendsProvider.notifier).flush();
        await tester.pump();
      });

      expect(logged, contains('[myemail] a held message did not go: '
          'SendFailed'));
      expect(logged.join('\n'), isNot(contains('dana@')));
    });

    testWidgets('a folder refresh after a send that failed, the same',
        (tester) async {
      final engine = _Gated();
      final container = ProviderContainer(overrides: [
        mailEngineProvider.overrideWithValue(engine),
      ]);
      addTearDown(container.dispose);
      await tester.runAsync(() => container.read(foldersProvider.future));
      engine.foldersFail = true;

      final logged = await logOf(() async {
        await tester.runAsync(() => sendWith(
              read: container.read,
              invalidate: container.invalidate,
              alive: () => true,
              draft: draft,
            ));
      });

      expect(logged, contains('[myemail] folder refresh after a send '
          'failed: StateError'));
      expect(logged.join('\n'), isNot(contains('dana@')));
    });
  });

  group('SMTP', () {
    final message = buildMimeMessage(
      draft: draft,
      account: const Account(
        id: 'a',
        displayName: 'Ron',
        emailAddress: 'ron@example.com',
        provider: MailProvider.gmail,
        authMethod: AuthMethod.appPassword,
        colorValue: 0xFF0F6CBD,
      ),
    );

    SmtpSender through(_Client client) => SmtpSender(
          host: 'smtp.example',
          user: 'ron@example.com',
          credentials: const PasswordCredentials('app-password'),
          newClient: () => client,
        );

    testWidgets(
        'a goodbye that never comes, once the server has the message, '
        'neither holds the send back nor leaves the connection open',
        (tester) async {
      // Awaited, it held "Message sent" back by up to five seconds.
      final client = _Client(() => Completer<em.SmtpResponse>().future);
      var sent = false;
      unawaited(through(client).send(message).then((_) => sent = true));
      await tester.pump();

      expect(client.commands, contains('MAIL FROM:<ron@example.com>'));
      expect(sent, isTrue);
      expect(client.disconnected, isFalse, reason: 'saying goodbye');

      await tester.pump(const Duration(seconds: 6));
      expect(client.disconnected, isTrue);
    });

    testWidgets('nor does one that fails', (tester) async {
      final client = _Client(() async => throw const SocketException('gone'));
      var sent = false;
      unawaited(through(client).send(message).then((_) => sent = true));
      await tester.pump();

      expect(sent, isTrue);
      expect(client.disconnected, isTrue);
    });
  });

  group('the engine', () {
    late FakeImapTransport server;
    late List<String> smtp;
    late CachedImapEngine engine;
    late List<String> logged;

    setUp(() {
      server = FakeImapTransport()
        ..folder('INBOX', role: FolderRole.inbox)
        ..folder('[Gmail]/Drafts', role: FolderRole.drafts)
        ..folder('[Gmail]/Sent Mail', role: FolderRole.sent);
      smtp = [];
      engine = CachedImapEngine(
        accountStore: MemoryAccountStore(),
        credentialStore: MemoryCredentialStore(),
        cache: MemoryCacheStore(),
        transportFactory: (_, _) => server,
        senderFactory: (_, _) => _Smtp(smtp),
      );
      logged = [];
      final wasPrinting = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) =>
          logged.add('$message');
      addTearDown(() => debugPrint = wasPrinting);
    });

    /// A reply to the Inbox's one message, saved to Drafts first.
    Future<Draft> savedReply() async {
      server.folder('INBOX').deliver(subject: 'Numbers');
      final account = await engine.addAccount(
        displayName: 'Personal',
        emailAddress: 'ron@example.com',
        provider: MailProvider.gmail,
        secret: 'abcdabcdabcdabcd',
      );
      await engine.loadFolders(account.id);
      final original =
          (await engine.loadMessages('${account.id}:INBOX')).single;
      final reply = Draft(
        accountId: account.id,
        kind: ComposeKind.reply,
        to: const [dana],
        subject: 'Re: Numbers',
        htmlBody: '<p>Yes.</p>',
        originalMessageId: original.id,
      );
      final savedAs = await engine.saveDraft(reply);
      expect(savedAs, isNotNull);
      return reply.withSavedAs(savedAs);
    }

    bool tidied(List<String> calls) =>
        calls.any((c) => c.startsWith('UID STORE [Gmail]/Drafts')) ||
        calls.contains('UID STORE INBOX 1 +MessageFlag.answered');

    test(
        'says it was accepted once the server has it, before the copy in '
        'Drafts and the mark, and then does both', () async {
      final reply = await savedReply();
      List<String>? callsWhenAccepted;
      var smtpWhenAccepted = 0;

      await engine.sendDraft(reply, onAccepted: () {
        callsWhenAccepted = [...server.calls];
        smtpWhenAccepted = smtp.length;
      });

      expect(smtpWhenAccepted, 1, reason: 'the server had it');
      expect(callsWhenAccepted, isNotNull, reason: 'told once');
      expect(tidied(callsWhenAccepted!), isFalse,
          reason: 'told before the tidying up');
      expect(server.calls,
          contains('UID STORE [Gmail]/Drafts 1 +MessageFlag.deleted'));
      expect(server.calls, contains('EXPUNGE [Gmail]/Drafts'));
      expect(server.calls, contains('UID STORE INBOX 1 +MessageFlag.answered'));
      expect(server.folder('[Gmail]/Drafts').messages, isEmpty);
    });

    test('one the server refuses is never said to be accepted', () async {
      final reply = await savedReply();
      smtp.add('refuse');
      var told = false;

      await expectLater(
        engine.sendDraft(reply, onAccepted: () => told = true),
        throwsA(isA<SendFailed>()),
      );
      expect(told, isFalse);
      expect(tidied(server.calls), isFalse,
          reason: 'the copy in Drafts is what is left of it');
    });

    test(
        'says in the log how long each part took, in counts and '
        'milliseconds only', () async {
      final reply = await savedReply();
      logged.clear();

      await engine.sendDraft(reply);

      final lines = logged.where((l) => l.contains('send ')).toList();
      expect(lines, hasLength(2), reason: lines.join('\n'));
      expect(
        lines[0],
        matches(RegExp(r'^\[myemail\] send \d+: gmail over SMTP, '
            r'0 attachments, credentials \d+ ms, building \d+ ms, '
            r'server \d+ ms, accepted after \d+ ms$')),
      );
      expect(
        lines[1],
        matches(RegExp(r'^\[myemail\] send \d+: then drafts copy \d+ ms, '
            r'marks \d+ ms, done after \d+ ms$')),
      );
      for (final private in ['dana', 'ron@', 'Numbers', 'Yes']) {
        expect(lines.join('\n'), isNot(contains(private)));
      }
    });

    test('a failure is said in the log by its type, not its words', () async {
      final reply = await savedReply();
      smtp.add('refuse');
      logged.clear();

      await expectLater(engine.sendDraft(reply), throwsA(isA<SendFailed>()));

      final lines = logged.where((l) => l.contains('send ')).toList();
      expect(
        lines.single,
        matches(RegExp(r'^\[myemail\] send \d+: gmail over SMTP, '
            r'0 attachments, credentials \d+ ms, building \d+ ms, '
            r'server \d+ ms, failed after \d+ ms: SendFailed$')),
      );
      expect(lines.single, isNot(contains('dana')));
    });

    test('the token, fetched within the send, is said beside the server',
        () async {
      final timing = SendTiming('outlook over Graph', attachments: 1);
      logged.clear();

      await timing.time('credentials', () async {});
      await timing.time('threading', () async {});
      await timing.time('server', () async {
        await timing.time(SendTiming.token, () async => 'token');
        await timing.time(SendTiming.token, () async => 'token');
      });
      timing.accepted();
      timing.done();

      expect(
        logged[0],
        matches(RegExp(r'^\[myemail\] send \d+: outlook over Graph, '
            r'1 attachment, credentials \d+ ms, threading \d+ ms, '
            r'server \d+ ms \(token \d+ ms\), accepted after \d+ ms$')),
      );
      expect(logged[1],
          matches(RegExp(r'^\[myemail\] send \d+: then nothing, done after '
              r'\d+ ms$')));
    });
  });
}

/// The sample engine, with a send held where a test says: before the
/// server has it, and after, while it tidies up.
class _Gated extends SampleMailEngine {
  Completer<void>? beforeAccepted;
  Completer<void>? afterAccepted;
  SendFailed? failure;
  final sent = <Draft>[];
  bool followUpsDone = false;
  int folderLoads = 0;
  bool foldersFail = false;
  final deleted = <String>[];

  @override
  Future<void> sendDraft(
    Draft draft, {
    void Function()? onAccepted,
  }) async {
    await beforeAccepted?.future;
    if (failure case final failure?) throw failure;
    sent.add(draft);
    onAccepted?.call();
    await afterAccepted?.future;
    followUpsDone = true;
  }

  @override
  Future<List<MailFolder>> loadFolders(String accountId) {
    folderLoads++;
    if (foldersFail) throw StateError('dana@example.com was not found.');
    return super.loadFolders(accountId);
  }

  @override
  Future<List<MessageMove>> deleteMessages(List<String> messageIds) {
    deleted.addAll(messageIds);
    return super.deleteMessages(messageIds);
  }
}

/// An SMTP client with a server of the test's own making: everything
/// accepted, and the goodbye answered as [goodbye] says.
class _Client extends em.SmtpClient {
  _Client(this.goodbye) : super('test');

  final Future<em.SmtpResponse> Function() goodbye;
  final commands = <String>[];
  bool _connected = false;
  bool disconnected = false;

  @override
  Future<ConnectionInfo> connectToServer(
    String host,
    int port, {
    bool isSecure = true,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    _connected = true;
    serverInfo = em.SmtpServerInfo(host, port, isSecure: isSecure)
      ..authMechanisms.add(em.AuthMechanism.plain);
    return ConnectionInfo(host, port, isSecure: isSecure);
  }

  @override
  bool get isConnected => _connected;

  @override
  Future<em.SmtpResponse> ehlo() async => em.SmtpResponse(['250 OK']);

  @override
  Future<em.SmtpResponse> authenticate(
    String name,
    String password, [
    em.AuthMechanism authMechanism = em.AuthMechanism.plain,
  ]) async =>
      em.SmtpResponse(['235 2.7.0 Accepted']);

  @override
  Future<em.SmtpResponse> sendCommand(SmtpCommand command) async {
    commands.add(command.command);
    return em.SmtpResponse(['250 2.0.0 OK queued']);
  }

  @override
  Future<em.SmtpResponse> quit() => goodbye();

  @override
  Future<void> disconnect() async {
    _connected = false;
    disconnected = true;
  }
}

/// Keeps a note of each message handed to it, and sends nothing: refuses
/// it, once told to.
class _Smtp extends SmtpSender {
  _Smtp(this.sent)
      : super(
          host: 'smtp.example',
          user: '',
          credentials: const PasswordCredentials(''),
        );

  final List<String> sent;

  @override
  Future<void> send(em.MimeMessage message) async {
    if (sent.remove('refuse')) {
      throw const SendFailed('dana@example.com is not a mailbox here.');
    }
    sent.add('sent');
  }
}

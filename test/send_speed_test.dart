import 'dart:async';

import 'package:enough_mail/enough_mail.dart' as em;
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
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/common/problem_view.dart';
import 'package:myemail/ui/compose/compose_screen.dart';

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
    return super.loadFolders(accountId);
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

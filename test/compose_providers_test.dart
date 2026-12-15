import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/data/compose/smtp_sender.dart';
import 'package:myemail/data/sample/sample_mail_engine.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/draft.dart';
import 'package:myemail/domain/mail_attachment.dart';
import 'package:myemail/domain/mail_folder.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/state/compose_providers.dart';
import 'package:myemail/state/folder_tree.dart' show kUnifiedInboxId;
import 'package:myemail/state/message_providers.dart';
import 'package:myemail/state/providers.dart';

/// What compose asks of the app before and after the screen: the draft it
/// opens with, and what a send or a save leaves behind.
void main() {
  /// A WidgetRef over [c], which is what these functions are written against.
  Future<WidgetRef> refOver(WidgetTester tester, ProviderContainer c) async {
    late WidgetRef captured;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: Consumer(builder: (_, ref, _) {
          captured = ref;
          return const SizedBox();
        }),
      ),
    );
    return captured;
  }

  ProviderContainer over(SampleMailEngine engine) {
    final c = ProviderContainer(
      overrides: [mailEngineProvider.overrideWithValue(engine)],
    );
    addTearDown(c.dispose);
    return c;
  }

  const draft = Draft(
    accountId: 'acct-personal',
    kind: ComposeKind.newMessage,
    to: [MailAddress(email: 'dana@example.com')],
    subject: 'Numbers',
    htmlBody: '<p>The figures for Thursday.</p>',
  );

  testWidgets('a reopened draft reaches the editor with no script in it',
      (tester) async {
    // A Drafts folder holds whatever other clients, server rules and shared
    // mailboxes put there, and the editor runs JavaScript with a bridge
    // that can send.
    final c = over(_Engine()
      ..body = const MailBody(
        text: 'Hi',
        html: '<p>Hi</p><img src="x" onerror="MyEmail.postMessage(1)">'
            '<script>MyEmail.postMessage(2)</script>',
      ));
    final ref = await refOver(tester, c);

    final opened = (await tester.runAsync(() => draftFromMessage(
          ref: ref,
          message: _message(
            id: 'acct-personal:[Gmail]/Drafts#7',
            to: const [MailAddress(email: 'dana@example.com')],
          ),
        )))!;

    expect(opened.htmlBody, contains('Hi'));
    expect(opened.htmlBody.toLowerCase(), isNot(contains('onerror')));
    expect(opened.htmlBody.toLowerCase(), isNot(contains('script')));
  });

  group('a reopened draft', () {
    Future<Draft> reopen(
      WidgetTester tester, {
      String? raw,
      bool hasAttachments = true,
    }) async {
      final c = over(_Engine()..raw = raw);
      final ref = await refOver(tester, c);
      return (await tester.runAsync(() => draftFromMessage(
            ref: ref,
            message: _message(
              id: 'acct-personal:[Gmail]/Drafts#7',
              to: const [MailAddress(email: 'dana@example.com')],
              hasAttachments: hasAttachments,
            ),
          )))!;
    }

    testWidgets('read whole replaces its copy in Drafts when saved',
        (tester) async {
      final opened = await reopen(tester, raw: _forwardedMime);

      expect(opened.savedAs, 'acct-personal:[Gmail]/Drafts#7');
      expect(opened.attachments, isNotEmpty);
      expect(opened.storedCopyUnread, isFalse);
    });

    testWidgets('shows the pictures it was saved with as parts',
        (tester) async {
      // A draft too large for Microsoft to take in one piece is saved with
      // its pictures as parts of their own, which the editor cannot show:
      // they are put back in as data, and are not files under it.
      final picture = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final saved = withPicturesAsParts(Draft(
        accountId: 'acct-personal',
        kind: ComposeKind.reply,
        subject: 'Re: Screenshots',
        htmlBody: '<p>Thanks.</p><img src="data:image/png;base64,'
            '${base64Encode(picture)}">',
      ));
      final raw = buildMimeMessage(draft: saved, account: _account)
          .renderMessage();
      final c = over(_Engine()
        ..raw = raw
        ..body = MailBody(text: 'Thanks.', html: saved.htmlBody));
      final ref = await refOver(tester, c);

      final opened = (await tester.runAsync(() => draftFromMessage(
            ref: ref,
            message: _message(
              id: 'acct-personal:Drafts#7',
              to: const [MailAddress(email: 'dana@example.com')],
            ),
          )))!;

      expect(opened.htmlBody, isNot(contains('cid:')));
      expect(opened.htmlBody,
          contains('data:image/png;base64,${base64Encode(picture)}'));
      expect(opened.attachments, isEmpty);
    });

    testWidgets("keeps another mail app's pictures as parts", (tester) async {
      // A draft written in Outlook, its logo a part named by Content-ID.
      // Put in as data, it was saved that way, and Outlook for Windows
      // shows a data: picture as a broken box.
      const logoId = 'image001.png@01DD2F3B.8B2E4F60';
      final logo = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      const html = '<p>Regards,</p><img src="cid:$logoId">';
      final raw = buildMimeMessage(
        draft: Draft(
          accountId: 'acct-personal',
          kind: ComposeKind.newMessage,
          subject: 'Quote',
          htmlBody: html,
          attachments: [
            DraftAttachment(
              fileName: 'image001.png',
              mimeType: 'image/png',
              bytes: logo,
              contentId: logoId,
            ),
          ],
        ),
        account: _account,
      ).renderMessage();
      final c = over(_Engine()
        ..raw = raw
        ..body = const MailBody(text: 'Regards,', html: html));
      final ref = await refOver(tester, c);

      final opened = (await tester.runAsync(() => draftFromMessage(
            ref: ref,
            message: _message(
              id: 'acct-personal:Drafts#8',
              to: const [MailAddress(email: 'dana@example.com')],
            ),
          )))!;

      expect(opened.htmlBody, contains('cid:$logoId'));
      expect(opened.htmlBody, isNot(contains('data:')));
      expect([for (final a in opened.attachments) a.contentId], [logoId]);
    });

    testWidgets('whose stored copy could not be fetched leaves that copy alone',
        (tester) async {
      // Offline, the body comes from the cache and the stored message not at
      // all, so the draft opened without its files and its Bcc. Saved or
      // sent, it replaced the one copy that still had them, for good.
      final opened = await reopen(tester);

      expect(opened.savedAs, isNull,
          reason: 'saving makes a copy of its own beside it');
      expect(opened.lostAttachmentNames, isNotEmpty);
      expect(opened.storedCopyUnread, isTrue);
    });

    testWidgets('with no files, still says its stored copy was not read',
        (tester) async {
      // Nothing to attach again, so nothing was said: Save left two drafts
      // with no word why, and Send went without the Bcc and left the sent
      // message in Drafts.
      final opened = await reopen(tester, hasAttachments: false);

      expect(opened.savedAs, isNull);
      expect(opened.lostAttachmentNames, isEmpty);
      expect(opened.storedCopyUnread, isTrue);
    });
  });

  testWidgets('Reply all leaves your other accounts off the copy',
      (tester) async {
    // The message reached two of your accounts. Answered from one, the
    // other was copied in, so the reply came back to your own inbox and
    // showed everyone on the thread your other address.
    final c = over(_Engine());
    final ref = await refOver(tester, c);
    await tester.runAsync(() => c.read(accountsProvider.future));

    final reply = (await tester.runAsync(() => buildDraft(
          ref: ref,
          kind: ComposeKind.replyAll,
          accountId: 'acct-personal',
          original: _message(
            id: 'acct-personal:INBOX#1',
            to: const [
              MailAddress(email: 'personal@example.com'),
              MailAddress(email: 'Projects@example.com'),
            ],
            cc: const [MailAddress(email: 'noa@example.com')],
          ),
        )))!;

    expect(reply.to.map((a) => a.email), ['dana@example.com']);
    expect(reply.cc.map((a) => a.email), ['noa@example.com']);
  });

  group("the quote's pictures", () {
    const html = '<p>Figures</p><img src="cid:logo@x" alt="Hadco Logo">';

    Future<Draft> build(
      WidgetTester tester,
      ComposeKind kind, {
      String raw = _forwardedMime,
    }) async {
      final engine = _Engine()
        ..body = const MailBody(text: 'Figures', html: html)
        ..raw = raw;
      final c = over(engine);
      final ref = await refOver(tester, c);
      await tester.runAsync(() => c.read(accountsProvider.future));
      return (await tester.runAsync(() => buildDraft(
            ref: ref,
            kind: kind,
            accountId: 'acct-personal',
            original: _message(id: 'acct-personal:INBOX#1'),
          )))!;
    }

    testWidgets('go into a reply as data, which the editor can show',
        (tester) async {
      // The editor loads nothing else, so a signature's logo in the quote
      // was a broken box; sent, the data goes out as a part again.
      final reply = await build(tester, ComposeKind.reply);

      expect(reply.htmlBody, contains('src="data:image/png;base64,'));
      expect(reply.htmlBody, isNot(contains('cid:logo@x')));
    });

    testWidgets('and a forward carries the files, but not those pictures '
        'twice', (tester) async {
      final forward = await build(tester, ComposeKind.forward);

      expect(forward.htmlBody, contains('src="data:image/png;base64,'));
      expect(forward.attachments.map((a) => a.fileName), ['report.pdf'],
          reason: 'the logo is in the body; a chip for it was a second copy');
    });

    testWidgets(
        'but a file sent in place that the text never shows goes with a '
        'forward, as a file', (tester) async {
      // iPhone Mail, scanners and phone gateways send a file "inline", with
      // a Content-ID nothing in the text points at. The reading pane shows
      // it as a file, and Forward left it behind without a word.
      final forward =
          await build(tester, ComposeKind.forward, raw: _withScanInPlace);

      expect(forward.attachments.map((a) => a.fileName),
          unorderedEquals(['scan.pdf', 'report.pdf']));
      expect(
        forward.attachments.firstWhere((a) => a.fileName == 'scan.pdf')
            .contentId,
        isNull,
        reason: 'attached, as it was shown, not hidden in the text',
      );
    });
  });

  group('once the server has it', () {
    testWidgets('a folder refresh that fails does not fail the send',
        (tester) async {
      // The message had gone. Reported as a failed send, Send came back on,
      // and a second tap sent it twice.
      final engine = _Engine();
      final c = over(engine);
      final ref = await refOver(tester, c);
      await tester.runAsync(() => c.read(foldersProvider.future));
      engine.foldersFail = true;

      await tester.runAsync(() => sendDraft(ref, draft));

      expect(engine.sent, hasLength(1));
    });

    testWidgets('what it answered shows so at once, in every list',
        (tester) async {
      // The engine marks the original in the cache as well as on the
      // server. The lists showing it read it again: its own folder's, and
      // the unified Inbox, which holds the same message in a list of its own.
      final c = over(SampleMailEngine());
      final ref = await refOver(tester, c);
      await tester.runAsync(() => c.read(foldersProvider.future));
      const inboxId = 'acct-personal:INBOX';
      Future<List<MailMessage>> list(String id) async =>
          (await tester.runAsync(() => c.read(messagesProvider(id).future)))!;
      final original = (await list(inboxId)).firstWhere((m) => !m.isAnswered);
      await list(kUnifiedInboxId);

      await tester.runAsync(() => sendDraft(
            ref,
            Draft(
              accountId: 'acct-personal',
              kind: ComposeKind.reply,
              to: [original.from],
              subject: 'Re: ${original.subject}',
              htmlBody: '<p>Yes.</p>',
              originalMessageId: original.id,
            ),
          ));

      for (final id in [inboxId, kUnifiedInboxId]) {
        final shown = (await list(id)).firstWhere((m) => m.id == original.id);
        expect(shown.isAnswered, isTrue, reason: id);
      }
    });

    testWidgets('nor the save, which says where the copy went',
        (tester) async {
      // Without where it went, the next save left a second copy in Drafts.
      final engine = _Engine();
      final c = over(engine);
      final ref = await refOver(tester, c);
      await tester.runAsync(() => c.read(foldersProvider.future));
      engine.foldersFail = true;

      final saved = (await tester.runAsync(() => saveDraft(ref, draft)))!;

      expect(saved.savedAs, isNotNull);
    });
  });
}

/// A forwarded message as the server keeps it: the body with its logo in
/// a related part under a Content-ID, and a PDF.
const _forwardedMime = 'MIME-Version: 1.0\r\n'
    'Subject: Numbers\r\n'
    'Content-Type: multipart/mixed; boundary="mix"\r\n'
    '\r\n'
    '--mix\r\n'
    'Content-Type: multipart/related; boundary="rel"\r\n'
    '\r\n'
    '--rel\r\n'
    'Content-Type: text/html; charset=utf-8\r\n'
    '\r\n'
    '<p>Figures</p><img src="cid:logo@x">\r\n'
    '--rel\r\n'
    'Content-Type: image/png; name="logo.png"\r\n'
    'Content-Transfer-Encoding: base64\r\n'
    'Content-ID: <logo@x>\r\n'
    'Content-Disposition: inline; filename="logo.png"\r\n'
    '\r\n'
    'iVBORw==\r\n'
    '--rel--\r\n'
    '--mix\r\n'
    'Content-Type: application/pdf; name="report.pdf"\r\n'
    'Content-Transfer-Encoding: base64\r\n'
    'Content-Disposition: attachment; filename="report.pdf"\r\n'
    '\r\n'
    'JVBERi0=\r\n'
    '--mix--\r\n';

const _account = Account(
  id: 'acct-personal',
  displayName: 'Ron',
  emailAddress: 'ron@example.com',
  provider: MailProvider.outlook,
  authMethod: AuthMethod.oauth,
  colorValue: 0xFF1565C0,
);

/// [_forwardedMime] with a scan sent in place, under a Content-ID the
/// text never names, as a phone or a scanner sends one.
const _withScanInPlace = 'MIME-Version: 1.0\r\n'
    'Subject: Numbers\r\n'
    'Content-Type: multipart/mixed; boundary="mix"\r\n'
    '\r\n'
    '--mix\r\n'
    'Content-Type: multipart/related; boundary="rel"\r\n'
    '\r\n'
    '--rel\r\n'
    'Content-Type: text/html; charset=utf-8\r\n'
    '\r\n'
    '<p>Figures</p><img src="cid:logo@x">\r\n'
    '--rel\r\n'
    'Content-Type: image/png; name="logo.png"\r\n'
    'Content-Transfer-Encoding: base64\r\n'
    'Content-ID: <logo@x>\r\n'
    'Content-Disposition: inline; filename="logo.png"\r\n'
    '\r\n'
    'iVBORw==\r\n'
    '--rel--\r\n'
    '--mix\r\n'
    'Content-Type: application/pdf; name="scan.pdf"\r\n'
    'Content-Transfer-Encoding: base64\r\n'
    'Content-ID: <scan-0001@scanner>\r\n'
    'Content-Disposition: inline; filename="scan.pdf"\r\n'
    '\r\n'
    'JVBERi0=\r\n'
    '--mix\r\n'
    'Content-Type: application/pdf; name="report.pdf"\r\n'
    'Content-Transfer-Encoding: base64\r\n'
    'Content-Disposition: attachment; filename="report.pdf"\r\n'
    '\r\n'
    'JVBERi0=\r\n'
    '--mix--\r\n';

MailMessage _message({
  required String id,
  List<MailAddress> to = const [],
  List<MailAddress> cc = const [],
  bool hasAttachments = false,
}) =>
    MailMessage(
      id: id,
      accountId: 'acct-personal',
      folderId: id.substring(0, id.lastIndexOf('#')),
      uid: int.parse(id.substring(id.lastIndexOf('#') + 1)),
      subject: 'Numbers',
      from: const MailAddress(email: 'dana@example.com', name: 'Dana'),
      to: to,
      cc: cc,
      date: DateTime(2026, 9, 20),
      preview: 'The figures',
      hasAttachments: hasAttachments,
    );

/// The sample engine with a body of the test's choosing, a record of what
/// it sent, and a folder listing that can be made to fail.
class _Engine extends SampleMailEngine {
  MailBody body = const MailBody(text: 'The figures');
  String? raw;
  bool foldersFail = false;
  final sent = <Draft>[];

  @override
  Future<MailBody> loadMessageBody(String messageId) async => body;

  @override
  Future<String> rawMessage(String messageId) async =>
      raw ?? (throw StateError('not kept'));

  /// The logo the quote names, and a file.
  @override
  Future<List<MailAttachment>> listAttachments(String messageId) async => [
        const MailAttachment(
          id: 'logo',
          name: 'logo.png',
          mimeType: 'image/png',
          sizeBytes: 4,
          isInline: true,
          contentId: 'logo@x',
        ),
        const MailAttachment(
          id: 'pdf',
          name: 'report.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 5,
        ),
      ];

  @override
  Future<Uint8List> fetchAttachment(String messageId, String id) async =>
      Uint8List.fromList([137, 80, 78, 71]);

  @override
  Future<void> sendDraft(
    Draft draft, {
    void Function()? onAccepted,
  }) async => sent.add(draft);

  @override
  Future<List<MailFolder>> loadFolders(String accountId) async {
    if (foldersFail) throw StateError('the listing broke');
    return super.loadFolders(accountId);
  }
}

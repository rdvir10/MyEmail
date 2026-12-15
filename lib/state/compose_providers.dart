import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart'
    show ProviderListenable, ProviderOrFamily;

import '../data/compose/mime_parts.dart';
import '../data/files/attached_message.dart';
import '../data/mail_engine.dart' show FindsByMessageId, MailEngine;
import '../data/compose/quote_builder.dart' show sanitiseForEditing;
import '../data/compose/reply_draft.dart';
import '../data/compose/smtp_sender.dart' show madePictureIdEnd;
import '../data/ui_state_store.dart';
import '../domain/address_suggestions.dart'
    show formatRecipient, splitRecipients;
import '../domain/draft.dart';
import '../domain/error_report.dart' show ReadableError;
import '../domain/mail_message.dart';
import '../domain/signature.dart';
import '../domain/html_safety.dart';
import 'contact_groups.dart' show forgottenAddressesProvider;
import 'contact_providers.dart' show sentThisSessionProvider;
import 'folder_tree.dart' show kUnifiedInboxId;
import 'message_providers.dart';
import 'providers.dart';
import 'attachment_providers.dart'
    show inlinePicturesProvider, maxInlinePictureBytes;

/// Per-account signatures, persisted with the rest of the UI state.
class Signatures extends Notifier<Map<String, Signature>> {
  @override
  Map<String, Signature> build() {
    final store = ref.watch(uiStateStoreProvider);
    listenSelf((_, next) => store.writeString(
          UiStateKeys.signatures,
          jsonEncode([for (final s in next.values) s.toJson()]),
        ));
    final raw = store.readString(UiStateKeys.signatures);
    if (raw == null || raw.isEmpty) return const {};
    return Signature.mapFromJson(raw) ?? const {};
  }

  void set(Signature signature) =>
      state = {...state, signature.accountId: signature};

  void remove(String accountId) => state = {
        for (final e in state.entries)
          if (e.key != accountId) e.key: e.value,
      };

  Signature forAccount(String accountId) =>
      state[accountId] ?? Signature(accountId: accountId);
}

final signaturesProvider =
    NotifierProvider<Signatures, Map<String, Signature>>(Signatures.new);

/// Build the draft a compose screen opens with.
///
/// Reply and forward need the original's body, which may not be cached, so
/// this is async and the screen shows a spinner until it resolves.
Future<Draft> buildDraft({
  required WidgetRef ref,
  required ComposeKind kind,
  required String accountId,
  MailMessage? original,
}) async {
  final signature = ref.read(signaturesProvider.notifier).forAccount(accountId);

  MailBody? body;
  if (original != null) {
    try {
      body = await ref.read(mailEngineProvider).loadMessageBody(original.id);
    } catch (_) {
      // Offline or gone: quote what the list already knows.
      body = MailBody(text: original.preview);
    }
  }

  final accounts = ref.read(accountsProvider).value ?? const [];

  var draft = draftFor(
    kind: kind,
    accountId: accountId,
    original: original,
    body: body,
    signature: signature,
    selfEmail: accounts
        .where((a) => a.id == accountId)
        .map((a) => a.emailAddress)
        .firstOrNull ??
        '',
    // A message that reached more than one of your accounts: Reply all
    // copied the others back in, so the answer landed in your own inbox and
    // told everyone on the thread about your other address.
    otherAccountEmails: [for (final a in accounts) a.emailAddress],
  );

  // The pictures the quote names by Content-ID, a signature's logo above
  // all, put in as data. The editor can show nothing else, so they were
  // broken boxes in every reply and forward; sent, the data goes out as
  // parts of the message again (withPicturesAsParts), so the recipient has
  // them too.
  final quoted = body?.html ?? '';
  if (original != null && namesInlinePictures(quoted)) {
    try {
      final pictures =
          await ref.read(inlinePicturesProvider(original.id).future);
      draft = draft.copyWith(
        htmlBody: withInlinePictures(draft.htmlBody, pictures),
      );
    } catch (e) {
      debugPrint('[myemail] the quote goes without its pictures: $e');
    }
  }

  // A forward carries the files, and the pictures the quote shows through
  // cid: links. It used to arrive with the text alone and nothing on the
  // screen saying the files were gone.
  final carriesFiles = original != null &&
      (original.hasAttachments || quoted.contains('cid:'));
  if (kind != ComposeKind.forward || !carriesFiles) return draft;
  try {
    final raw = await ref.read(mailEngineProvider).rawMessage(original.id);
    final named = contentIdsNamedIn(quoted);
    final stillLinked = contentIdsNamedIn(draft.htmlBody);
    return draft.copyWith(attachments: [
      for (final a in attachmentsInMime(raw, forward: true))
        if (_forwarded(a.contentId, named: named, stillLinked: stillLinked)
            case (goes: true, :final contentId))
          DraftAttachment(
            fileName: a.fileName,
            mimeType: a.mimeType,
            bytes: a.bytes,
            contentId: contentId,
            forwardedMessageId: a.forwardedMessageId,
          ),
    ]);
  } catch (_) {
    // Offline, or the message has gone: say so rather than send without.
    return draft.copyWith(
      lostAttachmentNames: const ["the forwarded message's attachments"],
    );
  }
}

/// A reply to or forward of [attached], an email that came attached to
/// another, from [accountId], the account the outer one came to. Written as
/// one to a message in the mailbox is: the same people, quote, signature and
/// threading headers, and for a forward its files. Everything it needs is in
/// the file, so nothing is fetched, and as it is in no folder, nothing is
/// marked answered or forwarded once it has gone.
Draft draftForAttached({
  required WidgetRef ref,
  required ComposeKind kind,
  required String accountId,
  required AttachedMessage attached,
}) {
  final accounts = ref.read(accountsProvider).value ?? const [];
  var draft = draftFor(
    kind: kind,
    accountId: accountId,
    original: attached.asOriginal(accountId),
    body: attached.body,
    signature: ref.read(signaturesProvider.notifier).forAccount(accountId),
    selfEmail: accounts
            .where((a) => a.id == accountId)
            .map((a) => a.emailAddress)
            .firstOrNull ??
        '',
    otherAccountEmails: [for (final a in accounts) a.emailAddress],
    inMailbox: false,
  );
  // The pictures the quote names by Content-ID, as data, as buildDraft
  // puts them in.
  if (attached.inlinePictures.isNotEmpty) {
    draft = draft.copyWith(
      htmlBody: withInlinePictures(draft.htmlBody, attached.inlinePictures),
    );
  }
  if (kind != ComposeKind.forward) return draft;

  // Its files, as buildDraft forwards them.
  final named = contentIdsNamedIn(attached.body.html ?? '');
  final stillLinked = contentIdsNamedIn(draft.htmlBody);
  final files = <DraftAttachment>[];
  final lost = <String>[];
  for (final f in attached.files) {
    final (:goes, :contentId) =
        _forwarded(f.contentId, named: named, stillLinked: stillLinked);
    if (!goes) continue;
    final bytes = attached.bytesOf(f);
    if (bytes == null || bytes.isEmpty) {
      lost.add(f.name);
      continue;
    }
    files.add(DraftAttachment(
      fileName: f.name,
      mimeType: f.mimeType,
      bytes: bytes,
      contentId: contentId,
    ));
  }
  return draft.copyWith(attachments: files, lostAttachmentNames: lost);
}

/// Whether a file of the message being forwarded goes with the forward,
/// and the Content-ID it goes under, by the one it had ([contentId]).
///
/// Not a picture the original's text showed in place ([named]) and the
/// quote now shows as data: it goes with the message that way, and as a
/// file of its own it was there twice, as a chip for every logo in the
/// signature. Every other file goes, under its Content-ID only while the
/// quote still links to it ([stillLinked]), and otherwise as a file
/// attached, the way the reading pane showed it. A file sent "inline"
/// under a Content-ID the text never names, as phones and scanners send
/// one, was left out of the forward without a word.
({bool goes, String? contentId}) _forwarded(
  String? contentId, {
  required Set<String> named,
  required Set<String> stillLinked,
}) {
  final cid = contentId?.toLowerCase();
  final linked = cid != null && stillLinked.contains(cid);
  return (
    goes: cid == null || linked || !named.contains(cid),
    contentId: linked ? contentId : null,
  );
}

/// Save a draft to the Drafts folder and refresh the tree so it shows there.
///
/// Returns the draft as it now stands, carrying where it was saved, so a
/// second save replaces this copy instead of leaving two.
Future<Draft> saveDraft(WidgetRef ref, Draft draft) async {
  final savedAs = await ref.read(mailEngineProvider).saveDraft(draft);
  await _refreshAfter(ref, draft.accountId, 'save');
  // The screen that asked can close while the save is under way, taking
  // its ref with it. Where the copy went is still the answer: thrown away
  // with the ref's complaint, a copy saved in the background could not be
  // found to take out again.
  if (savedAs != null && ref.context.mounted) {
    final folderId = savedAs.substring(0, savedAs.lastIndexOf('#'));
    ref.invalidate(messagesProvider(folderId));
    // The copy it replaced was in the same folder, so one invalidation covers
    // both the arrival and the removal.
  }
  // withSavedAs, not copyWith: a save that could not say where it landed
  // returns null, and the old copy it names has been deleted by then, so
  // keeping its name would point the next save at nothing.
  return draft.withSavedAs(savedAs);
}

/// The folder tree brought up to date after a send or a save that has
/// already happened.
///
/// A failure here is not the send's or the save's. Reported as theirs, it
/// turned Send back on for a message that had gone, and a second tap sent it
/// twice; a second Save left two copies in Drafts. The next refresh puts the
/// counts right, so it is only logged.
Future<void> _refreshAfter(WidgetRef ref, String accountId, String what) async {
  // The screen that asked has closed, and its ref reaches nothing now.
  if (!ref.context.mounted) return;
  try {
    await ref.read(foldersProvider.notifier).refreshAccount(accountId);
  } catch (e) {
    debugPrint('[myemail] folder refresh after a $what failed: $e');
  }
}

/// Reopen a message from the Drafts folder as something editable.
///
/// To and Cc come from the message list. Bcc, the thread it answers and the
/// attachments are only in the saved message itself, so that is fetched
/// once as it is stored. Without it a reopened draft went out without its
/// Cc and Bcc, started a new thread, and dropped its files; saving it again
/// replaced the server copy with the same losses. If the stored message
/// cannot be fetched, the draft still opens, says what it could not bring
/// back, and is saved as a copy of its own: the stored one, which has it,
/// is left where it is.
Future<Draft> draftFromMessage({
  required WidgetRef ref,
  required MailMessage message,
}) async {
  final engine = ref.read(mailEngineProvider);
  final MailBody body;
  try {
    body = await engine.loadMessageBody(message.id);
  } catch (e) {
    // Not opened with the preview standing in for it. That looked like the
    // draft, and saving it replaced the whole of the real one in Drafts
    // with its first line.
    throw DraftNotLoaded(e);
  }
  final draft = Draft(
    accountId: message.accountId,
    kind: ComposeKind.newMessage,
    to: message.to,
    cc: message.cc,
    subject: message.subject == '(No subject)' ? '' : message.subject,
    // Cleaned like a quote: a Drafts folder can hold messages written by
    // other clients, and the editor runs JavaScript.
    htmlBody: body.html == null
        ? _asHtml(body.text)
        : sanitiseForEditing(body.html!, ownDraft: true),
    inReplyTo: message.inReplyTo,
  );

  try {
    final raw = await engine.rawMessage(message.id);
    final headers = savedDraftHeaders(raw);
    final (:html, :files) =
        _picturesAsData(draft.htmlBody, attachmentsInMime(raw));
    // A reply or forward put away to Drafts stays one, to its original
    // wherever that is filed now: in its conversation, and marking the
    // original once it has gone. Not found, it is a new message, as a
    // reopened draft always was.
    final original =
        await _messageWithId(engine, headers.original, message.accountId);
    return draft.copyWith(
      htmlBody: html,
      kind: original == null ? null : headers.kind,
      originalMessageId: original,
      bcc: headers.bcc,
      inReplyTo: headers.inReplyTo,
      references: headers.references,
      attachments: files,
      savedAs: message.id,
      importance: headers.importance,
      requestReadReceipt: headers.requestReadReceipt,
    );
  } catch (_) {
    // Not saved over the stored copy. Opened without its files and its
    // Bcc, saving or sending used to replace the one copy that still had
    // them, and they were gone for good. Said even with no files to miss:
    // a Bcc is never in the message list, so it may be lost either way.
    return draft.copyWith(
      lostAttachmentNames:
          message.hasAttachments ? const ['the original attachment'] : const [],
      storedCopyUnread: true,
    );
  }
}

/// [html] with the pictures it names by Content-ID that are among [files],
/// and that this app made parts of ([madePictureIdEnd]), put back in as
/// data, as [buildDraft] does for a quote, and [files] without them; up to
/// [maxInlinePictureBytes] between them, past which the rest stay files.
///
/// A draft too large for Microsoft to take in one piece is saved with its
/// pictures as parts of their own (see CachedImapEngine.saveDraft), and the
/// editor has nothing to show a cid: link with: reopened, they were broken
/// boxes, with each picture a file under the message as well.
///
/// Not another mail app's pictures. A draft written in Outlook keeps its
/// logo as a part, and put in as data it was saved that way, which Outlook
/// for Windows shows as a broken box.
({String html, List<DraftAttachment> files}) _picturesAsData(
  String html,
  List<DraftAttachment> files,
) {
  final named = contentIdsNamedIn(html);
  if (named.isEmpty) return (html: html, files: files);
  final pictures = <String, String>{};
  final kept = <DraftAttachment>[];
  var room = maxInlinePictureBytes;
  for (final f in files) {
    final id = f.contentId?.toLowerCase();
    final type = f.mimeType.toLowerCase().split(';').first.trim();
    if (id == null ||
        !id.endsWith(madePictureIdEnd) ||
        !named.contains(id) ||
        !type.startsWith('image/')) {
      kept.add(f);
    } else if (pictures.containsKey(id)) {
      // The same picture twice: it is in already.
    } else if (f.bytes.length <= room) {
      room -= f.bytes.length;
      pictures[id] = 'data:$type;base64,${base64Encode(f.bytes)}';
    } else {
      kept.add(f);
    }
  }
  return (html: withInlinePictures(html, pictures), files: kept);
}

/// The message carrying [messageId] that [engine] holds, preferring
/// [accountId]'s, or null where there is none, or no way to look. Never
/// throws: a draft opens whether or not its original is found.
Future<String?> _messageWithId(
  MailEngine engine,
  String? messageId,
  String accountId,
) async {
  if (messageId == null || engine is! FindsByMessageId) return null;
  try {
    return await (engine as FindsByMessageId)
        .messageWithId(messageId, accountId: accountId);
  } catch (e) {
    debugPrint('[myemail] the original of a draft was not looked for: $e');
    return null;
  }
}

/// Resend This Message, as Outlook has it: a message from Sent opened as a
/// new one, to the same people (Bcc included), with the same subject, text
/// and files, and the same importance and receipt request. It stays in the
/// conversation it was in, and the copy in Sent is left where it is.
///
/// The files and the Bcc are only in the stored message, so it is fetched
/// whole; a message that cannot be is not opened rather than opened short.
Future<Draft> draftForResend({
  required WidgetRef ref,
  required MailMessage message,
}) async {
  final engine = ref.read(mailEngineProvider);
  final MailBody body;
  final String raw;
  try {
    body = await engine.loadMessageBody(message.id);
    raw = await engine.rawMessage(message.id);
  } catch (e) {
    throw DraftNotLoaded(e, resend: true);
  }
  final headers = savedDraftHeaders(raw);
  return Draft(
    accountId: message.accountId,
    kind: ComposeKind.newMessage,
    to: message.to,
    cc: message.cc,
    bcc: headers.bcc,
    subject: message.subject == '(No subject)' ? '' : message.subject,
    // Cleaned as a draft is: it is your own text, but the editor runs
    // JavaScript, and Sent can hold mail another client wrote.
    htmlBody: body.html == null
        ? _asHtml(body.text)
        : sanitiseForEditing(body.html!, ownDraft: true),
    attachments: attachmentsInMime(raw),
    inReplyTo: headers.inReplyTo,
    references: headers.references,
    importance: headers.importance,
    requestReadReceipt: headers.requestReadReceipt,
  );
}

/// A saved draft that could not be read, so it was not opened.
class DraftNotLoaded implements Exception, ReadableError {
  const DraftNotLoaded(this.cause, {this.resend = false});

  final Object cause;

  /// A sent message being opened to send again, not a draft.
  final bool resend;

  @override
  String get message {
    final what = resend
        ? 'This message could not be opened to send again'
        : 'This draft could not be opened';
    return cause is ReadableError
        ? '$what: ${(cause as ReadableError).message}'
        : '$what. Try again once connected.';
  }

  @override
  String toString() => message;
}

/// One line each, with no gap between them, as the editor writes lines.
String _asHtml(String text) => text.isEmpty
    ? '<div><br></div>'
    : text
        .split('\n')
        .map((line) => '<div>${line.isEmpty ? '<br>' : _escape(line)}</div>')
        .join();

String _escape(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

/// Send a draft and, on success, refresh what the result touched.
Future<void> sendDraft(WidgetRef ref, Draft draft) => sendWith(
      read: ref.read,
      invalidate: ref.invalidate,
      alive: () => ref.context.mounted,
      draft: draft,
    );

/// [sendDraft] through whichever ref there is: a screen's, or the app's
/// (see HeldSends), for a message sent from a window that closes before
/// what follows the send is done. [alive] says whether that ref still
/// reaches anything, for the refresh after.
///
/// [onAccepted] is told once, as soon as the server has the message, and
/// always before the returned future completes: everything after it (the
/// engine's tidying up, the folders read again) still runs to the end, and
/// nothing in it fails the send. A send that fails throws as it always did,
/// and [onAccepted] is never told.
Future<void> sendWith({
  required T Function<T>(ProviderListenable<T> provider) read,
  required void Function(ProviderOrFamily provider) invalidate,
  required bool Function() alive,
  required Draft draft,
  void Function()? onAccepted,
}) async {
  final clock = Stopwatch()..start();
  var accepted = false;
  int? acceptedAt;
  void accept() {
    if (accepted) return;
    accepted = true;
    acceptedAt = clock.elapsedMilliseconds;
    // What is told cannot make the send fail: a bar that cannot be shown
    // is no failed send. Taken for one, a message that had gone would be
    // opened to be sent again.
    try {
      onAccepted?.call();
    } catch (e) {
      debugPrint('[myemail] after a send was accepted: ${e.runtimeType}');
    }
  }

  try {
    await read(mailEngineProvider).sendDraft(draft, onAccepted: accept);
  } catch (e) {
    // Before the server had it: the send failed, as ever.
    if (!accepted) rethrow;
    // After: tidying up, which is not the send's.
    debugPrint('[myemail] after a send: ${e.runtimeType}');
  }
  // An engine with nothing to do after the send says so as it returns.
  accept();
  try {
    await _afterSending(
      read: read,
      invalidate: invalidate,
      alive: alive,
      draft: draft,
      clock: clock,
      acceptedAt: acceptedAt!,
    );
  } catch (e) {
    debugPrint('[myemail] after a send: ${e.runtimeType}');
  }
}

/// What a send is followed by once the server has the message: the people
/// on it suggested first, the folders read again, the lists that show what
/// it answered drawn again. Timed in the log, beside the engine's own.
Future<void> _afterSending({
  required T Function<T>(ProviderListenable<T> provider) read,
  required void Function(ProviderOrFamily provider) invalidate,
  required bool Function() alive,
  required Draft draft,
  required Stopwatch clock,
  required int acceptedAt,
}) async {
  // Suggested first from now on, before the Sent folder syncs them in, and
  // again where one had been taken out of the suggestions.
  final everyone = [...draft.to, ...draft.cc, ...draft.bcc];
  read(sentThisSessionProvider).note(everyone, DateTime.now());
  read(forgottenAddressesProvider.notifier).remember(everyone);
  // A refresh that fails is not the send's: see [_refreshAfter].
  final folders = Stopwatch();
  if (alive()) {
    folders.start();
    try {
      await read(foldersProvider.notifier).refreshAccount(draft.accountId);
    } catch (e) {
      // Its type only: what a server says can carry an address.
      debugPrint('[myemail] folder refresh after a send failed: '
          '${e.runtimeType}');
    }
    folders.stop();
  }
  debugPrint('[myemail] send: accepted after $acceptedAt ms; then folders '
      '${folders.elapsedMilliseconds} ms, all done after '
      '${clock.elapsedMilliseconds} ms');
  if (!alive()) return;
  // What it replied to or forwarded is marked now, in the cache too, so
  // every list that shows one of them reads it again: its own folder's, and
  // the unified Inbox, which holds the same messages under another list.
  final marked = {
    ?draft.originalMessageId,
    for (final a in draft.attachments) ?a.forwardedMessageId,
  };
  if (marked.isEmpty) return;
  for (final folderId in {
    for (final id in marked) id.substring(0, id.lastIndexOf('#')),
    kUnifiedInboxId,
  }) {
    invalidate(messagesProvider(folderId));
  }
}

/// Parse a recipients field: commas or semicolons, optional display names,
/// which may be quoted and may then hold commas of their own.
List<MailAddress> parseAddresses(String raw) {
  final result = <MailAddress>[];
  for (final part in splitRecipients(raw)) {
    final trimmed = part.trim();
    if (trimmed.isEmpty) continue;
    final angled = RegExp(r'^(.*)<([^<>]+)>$').firstMatch(trimmed);
    if (angled != null) {
      var name = angled.group(1)!.trim();
      if (name.length >= 2 && name.startsWith('"') && name.endsWith('"')) {
        name = name
            .substring(1, name.length - 1)
            .replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!);
      }
      result.add(MailAddress(
        email: angled.group(2)!.trim(),
        name: name.isEmpty ? null : name,
      ));
    } else {
      result.add(MailAddress(email: trimmed));
    }
  }
  return result;
}

/// Who a new message is to when another app or a mailto: link says so:
/// [to], [cc] and [bcc] as such lists come, an address each or several
/// with commas between, and each address once, ignoring case, in the first
/// of the three that names it. Apps often name one twice: a "Send feedback"
/// puts it in the link and in the list beside it, and the message opened
/// with it twice in To.
({List<MailAddress> to, List<MailAddress> cc, List<MailAddress> bcc})
    recipientsOnce(List<String> to, List<String> cc, List<String> bcc) {
  final seen = <String>{};
  List<MailAddress> once(List<String> given) => [
        for (final a in parseAddresses(given.join(', ')))
          if (seen.add(a.email.toLowerCase())) a,
      ];
  return (to: once(to), cc: once(cc), bcc: once(bcc));
}

/// What a recipients field shows for a parsed list.
String formatAddresses(List<MailAddress> addresses) => addresses
    .map((a) => formatRecipient(a.name, a.email))
    .join(', ');

/// Whether every address looks like an address. Deliberately loose: the
/// server is the real authority, and a strict regex rejects valid addresses.
bool addressesLookValid(List<MailAddress> addresses) =>
    addresses.every((a) =>
        a.email.contains('@') &&
        !a.email.startsWith('@') &&
        !a.email.endsWith('@') &&
        !a.email.contains(' '));

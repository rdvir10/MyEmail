import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/domain/password_expiry.dart';
import 'package:myemail/data/auth/oauth_token.dart';
import 'package:myemail/data/mail_engine.dart';
import 'package:myemail/domain/calendar_event.dart';
import 'package:myemail/data/mailbox_settings/server_settings.dart';
import 'package:myemail/data/sample/sample_mail_engine.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/draft.dart';
import 'package:myemail/domain/folder_role.dart';
import 'package:myemail/domain/mail_folder.dart';
import 'package:myemail/domain/address_suggestions.dart';
import 'package:myemail/domain/mail_attachment.dart';
import 'package:myemail/domain/calendar_invite.dart';
import 'package:myemail/domain/calendar_meeting.dart';
import 'package:myemail/domain/meeting.dart';
import 'package:myemail/domain/mail_message.dart';
import 'package:myemail/domain/message_move.dart';
import 'package:myemail/state/folder_tree.dart';
import 'package:myemail/state/message_providers.dart';
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/messages/message_tile.dart';
import 'package:myemail/ui/shell/app_shell.dart';
import 'package:myemail/ui/messages/reading_pane.dart';

/// Refuses every flag change, as a server that is unreachable would.
class _RefusingEngine implements MailEngine {
  final _inner = SampleMailEngine();

  @override
  Future<void> setRead(String messageId, bool isRead) async =>
      throw const ConnectionFailed('offline');

  @override
  Future<void> setFlagged(String messageId, bool isFlagged) async =>
      throw const ConnectionFailed('offline');

  @override
  Future<void> setMessagesRead(List<String> messageIds, bool isRead) async =>
      throw const ConnectionFailed('offline');

  @override
  Future<void> setMessagesFlagged(
    List<String> messageIds,
    bool isFlagged,
  ) async =>
      throw const ConnectionFailed('offline');

  @override
  Future<List<Account>> loadAccounts() => _inner.loadAccounts();

  @override
  Future<void> reorderAccounts(List<String> accountIds) =>
      _inner.reorderAccounts(accountIds);
  @override
  Future<Account> addAccount({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required String secret,
  }) =>
      _inner.addAccount(
          displayName: displayName,
          emailAddress: emailAddress,
          provider: provider,
          secret: secret);
  @override
  Future<Account> addOAuthAccount({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required OAuthToken token,
    String? signedInAs,
  }) =>
      _inner.addOAuthAccount(
          displayName: displayName,
          emailAddress: emailAddress,
          provider: provider,
          token: token,
          signedInAs: signedInAs);
  @override
  Future<Account> updateAccount({
    required String accountId,
    String? displayName,
    int? colorValue,
    String? senderName,
  }) =>
      _inner.updateAccount(
        accountId: accountId,
        displayName: displayName,
        colorValue: colorValue,
      );

  @override
  Future<void> updateAppPassword({
    required String accountId,
    required String secret,
  }) =>
      _inner.updateAppPassword(accountId: accountId, secret: secret);

  @override
  Future<void> updateOAuthToken({
    required String accountId,
    required OAuthToken token,
    String? signedInAs,
  }) =>
      _inner.updateOAuthToken(
          accountId: accountId, token: token, signedInAs: signedInAs);

  @override
  Future<void> removeAccount(String accountId) => _inner.removeAccount(accountId);
  @override
  Future<List<MailFolder>> loadFolders(String accountId) =>
      _inner.loadFolders(accountId);

  @override
  Future<List<MailFolder>> cachedFolders(String accountId) =>
      _inner.cachedFolders(accountId);
  @override
  Future<FolderRename> renameFolder(String folderId, String newName) =>
      _inner.renameFolder(folderId, newName);
  @override
  Future<FolderRename> moveFolder(String folderId, String? newParentId) =>
      _inner.moveFolder(folderId, newParentId);
  @override
  Future<void> deleteFolder(String folderId) => _inner.deleteFolder(folderId);
  @override
  Future<MailFolder> createFolder({
    required String accountId,
    required String name,
    String? parentId,
  }) =>
      _inner.createFolder(accountId: accountId, name: name, parentId: parentId);
  @override
  Future<void> markAllRead(String folderId) => _inner.markAllRead(folderId);
  @override
  Future<void> emptyFolder(String folderId) => _inner.emptyFolder(folderId);
  @override
  Future<List<MailMessage>> loadMessages(String folderId,
          {int offset = 0, int limit = 50}) =>
      _inner.loadMessages(folderId, offset: offset, limit: limit);

  @override
  Future<List<MailMessage>> cachedMessages(String folderId,
          {int offset = 0, int limit = 50}) =>
      _inner.cachedMessages(folderId, offset: offset, limit: limit);
  @override
  Future<MailMessage?> cachedMessage(String messageId) =>
      _inner.cachedMessage(messageId);

  @override
  Future<MailBody> loadMessageBody(String messageId) =>
      _inner.loadMessageBody(messageId);

  @override
  Future<List<MailAttachment>> listAttachments(String messageId) =>
      _inner.listAttachments(messageId);

  @override
  Future<List<AddressSuggestion>> recentAddresses() =>
      _inner.recentAddresses();

  @override
  Future<List<AddressSuggestion>> searchPeople(String query) =>
      _inner.searchPeople(query);

  @override
  Future<void> warmPeopleSearch() => _inner.warmPeopleSearch();

  @override
  Future<PeopleSearchAccess> peopleSearchAccess(String accountId) =>
      _inner.peopleSearchAccess(accountId);

  @override
  Future<PasswordAge> passwordAge(String accountId) =>
      _inner.passwordAge(accountId);

  @override
  ContactSyncService get contactSync => _inner.contactSync;

  @override
  Future<Uint8List> fetchAttachment(String messageId, String attachmentId) =>
      _inner.fetchAttachment(messageId, attachmentId);

  @override
  Future<String> rawMessage(String messageId) => _inner.rawMessage(messageId);

  @override
  Future<void> respondToInvite(
    String messageId,
    CalendarInvite invite,
    InviteResponse response, {
    String note = '',
    bool send = true,
    TimeSpan? proposal,
  }) =>
      _inner.respondToInvite(
        messageId,
        invite,
        response,
        note: note,
        send: send,
        proposal: proposal,
      );

  @override
  bool canProposeNewTime(String accountId) =>
      _inner.canProposeNewTime(accountId);

  @override
  bool canAnswerQuietly(String accountId) =>
      _inner.canAnswerQuietly(accountId);

  @override
  Future<void> setFollowUp(
    List<String> messageIds, {
    DateTime? due,
    bool complete = false,
  }) =>
      _inner.setFollowUp(messageIds, due: due, complete: complete);

  @override
  Future<List<MessageMove>> snooze(List<String> messageIds, DateTime until) =>
      _inner.snooze(messageIds, until);

  @override
  Future<int> wakeSnoozed({DateTime? now}) => _inner.wakeSnoozed(now: now);

  @override
  Future<DateTime?> nextSnoozeWake() => _inner.nextSnoozeWake();

  @override
  Future<List<MailMessage>> flaggedMessages(
    String accountId, {
    int limit = 100,
  }) =>
      _inner.flaggedMessages(accountId, limit: limit);

  @override
  Future<List<MailMessage>> cachedFlagged(
    String accountId, {
    int limit = 100,
  }) =>
      _inner.cachedFlagged(accountId, limit: limit);

  @override
  Future<List<MailTip>> mailTips(String accountId, List<String> emails) =>
      _inner.mailTips(accountId, emails);

  @override
  Future<List<CalendarEvent>> calendarEvents(
    String accountId,
    DateTime start,
    DateTime end,
  ) =>
      _inner.calendarEvents(accountId, start, end);

  @override
  Future<KeptCalendar> keptCalendarEvents(
    String accountId,
    DateTime start,
    DateTime end,
  ) =>
      _inner.keptCalendarEvents(accountId, start, end);

  @override
  Future<List<CalendarInfo>> calendarsOf(String accountId) =>
      _inner.calendarsOf(accountId);

  @override
  Future<List<CalendarInfo>> keptCalendarsOf(String accountId) =>
      _inner.keptCalendarsOf(accountId);

  @override
  Future<Map<String, String>> messageHeaders(
    String messageId,
    List<String> names,
  ) =>
      _inner.messageHeaders(messageId, names);

  @override
  Future<void> respondToEvent(
    CalendarEvent event,
    InviteResponse response, {
    String note = '',
    bool send = true,
    TimeSpan? proposal,
    bool wholeSeries = false,
  }) =>
      _inner.respondToEvent(event, response,
          note: note, send: send, proposal: proposal, wholeSeries: wholeSeries);

  @override
  Future<EventNotes> eventNotes(
    CalendarEvent event, {
    bool wholeSeries = false,
  }) =>
      _inner.eventNotes(event, wholeSeries: wholeSeries);

  @override
  Future<void> updateEvent(
    CalendarEvent event,
    EventChange change, {
    bool wholeSeries = false,
  }) =>
      _inner.updateEvent(event, change, wholeSeries: wholeSeries);

  @override
  Future<void> cancelEvent(
    CalendarEvent event, {
    String note = '',
    bool wholeSeries = false,
  }) =>
      _inner.cancelEvent(event, note: note, wholeSeries: wholeSeries);

  @override
  Future<void> removeEvent(
    CalendarEvent event, {
    bool wholeSeries = false,
  }) =>
      _inner.removeEvent(event, wholeSeries: wholeSeries);

  @override
  Future<void> forwardEvent(
    CalendarEvent event,
    List<MailAddress> to, {
    String note = '',
  }) =>
      _inner.forwardEvent(event, to, note: note);

  @override
  ServerSettings? serverSettings(String accountId) =>
      _inner.serverSettings(accountId);

  @override
  Future<Account> addSharedMailbox({
    required String viaAccountId,
    required String emailAddress,
    required String displayName,
  }) =>
      _inner.addSharedMailbox(
        viaAccountId: viaAccountId,
        emailAddress: emailAddress,
        displayName: displayName,
      );

  @override
  Future<List<TimeSpan>> busyTimes(
    String accountId,
    DateTime start,
    DateTime end,
  ) =>
      _inner.busyTimes(accountId, start, end);

  @override
  Future<Map<String, List<TimeSpan>?>> schedules(
    String accountId,
    List<String> emails,
    DateTime start,
    DateTime end,
  ) =>
      _inner.schedules(accountId, emails, start, end);

  @override
  Future<CalendarMeeting?> meetingOnCalendar(
    String messageId,
    CalendarInvite invite,
  ) =>
      _inner.meetingOnCalendar(messageId, invite);

  @override
  Future<void> removeFromCalendar(CalendarMeeting meeting) =>
      _inner.removeFromCalendar(meeting);

  @override
  Future<void> moveMeeting(CalendarMeeting meeting, CalendarInvite proposal) =>
      _inner.moveMeeting(meeting, proposal);

  @override
  Future<PreparedMeeting?> prepareOnlineMeeting(MeetingDraft meeting) =>
      _inner.prepareOnlineMeeting(meeting);

  @override
  Future<bool> discardPreparedMeeting(PreparedMeeting prepared) =>
      _inner.discardPreparedMeeting(prepared);

  @override
  Future<CreatedMeeting> createMeeting(MeetingDraft meeting) =>
      _inner.createMeeting(meeting);

  @override
  Future<List<OnlineMeetingKind>> onlineMeetingsFor(String accountId) =>
      _inner.onlineMeetingsFor(accountId);
  @override
  Future<List<MessageMove>> moveMessages(
    List<String> messageIds,
    String toFolderId,
  ) =>
      _inner.moveMessages(messageIds, toFolderId);
  @override
  Future<List<MessageMove>> deleteMessages(List<String> messageIds) =>
      _inner.deleteMessages(messageIds);

  @override
  Future<void> undoMoves(List<MessageMove> moves) => _inner.undoMoves(moves);

  @override
  Future<List<MailMessage>> searchMessages(
    String query,
    SearchScope scope, {
    int limit = 100,
    SearchField field = SearchField.all,
  }) =>
      _inner.searchMessages(query, scope, limit: limit, field: field);

  @override
  Future<List<MailMessage>> filterMessages(
    String folderId,
    MessageFilter filter, {
    int limit = 100,
  }) =>
      _inner.filterMessages(folderId, filter, limit: limit);

  @override
  Future<OpenedHeaders> openedHeaders(String messageId) =>
      _inner.openedHeaders(messageId);

  @override
  bool answersReadReceipts(String accountId) =>
      _inner.answersReadReceipts(accountId);

  @override
  Future<void> sendReadReceipt(String messageId) =>
      _inner.sendReadReceipt(messageId);

  @override
  Future<void> declineReadReceipt(String messageId) =>
      _inner.declineReadReceipt(messageId);

  @override
  bool canRecoverDeleted(String accountId) =>
      _inner.canRecoverDeleted(accountId);

  @override
  Future<List<RecoverableMessage>> recoverableMessages(
    String accountId, {
    String query = '',
    int offset = 0,
    int limit = 50,
  }) =>
      _inner.recoverableMessages(
        accountId,
        query: query,
        offset: offset,
        limit: limit,
      );

  @override
  Future<int> recoverMessages(String accountId, List<String> ids) =>
      _inner.recoverMessages(accountId, ids);

  @override
  Future<void> sendDraft(Draft draft, {void Function()? onAccepted}) =>
      _inner.sendDraft(draft, onAccepted: onAccepted);

  @override
  Future<String?> saveDraft(Draft draft) => _inner.saveDraft(draft);

  @override
  Future<void> discardDraft(String savedAs) => _inner.discardDraft(savedAs);
}

void main() {
  group('Messages notifier', () {
    ProviderContainer container({MailEngine? engine}) {
      final c = ProviderContainer(overrides: [
        if (engine != null) mailEngineProvider.overrideWithValue(engine),
      ]);
      addTearDown(c.dispose);
      return c;
    }

    test('setRead updates the list and the folder unread count', () async {
      final c = container();
      await c.read(foldersProvider.future);
      const folderId = 'acct-personal:INBOX';
      final list = await c.read(messagesProvider(folderId).future);
      final target = list.firstWhere((m) => !m.isRead);
      final unreadBefore = c.read(folderIndexProvider)[folderId]!.unreadCount;

      await c.read(messagesProvider(folderId).notifier).setRead(target.id, true);

      final after = c.read(messagesProvider(folderId)).value!;
      expect(after.firstWhere((m) => m.id == target.id).isRead, isTrue);
      expect(
        c.read(folderIndexProvider)[folderId]!.unreadCount,
        unreadBefore - 1,
      );
    });

    test('a refused change is rolled back and rethrown', () async {
      final c = container(engine: _RefusingEngine());
      await c.read(foldersProvider.future);
      const folderId = 'acct-personal:INBOX';
      final list = await c.read(messagesProvider(folderId).future);
      final target = list.firstWhere((m) => !m.isRead);

      await expectLater(
        c.read(messagesProvider(folderId).notifier).setRead(target.id, true),
        throwsA(isA<ConnectionFailed>()),
      );
      final after = c.read(messagesProvider(folderId)).value!;
      expect(after.firstWhere((m) => m.id == target.id).isRead, isFalse);
    });

    // Both lists already built, as they are once each has been looked at.
    // Read for the first time after the change, the other list was fresh
    // whether or not anything told it to be.
    test('a change made through the unified inbox reaches the real folder',
        () async {
      final c = container();
      await c.read(foldersProvider.future);
      final unified = await c.read(messagesProvider(kUnifiedInboxId).future);
      final target = unified.firstWhere((m) => !m.isFlagged);
      c.listen(messagesProvider(target.folderId), (_, _) {});
      final before = await c.read(messagesProvider(target.folderId).future);
      expect(before.firstWhere((m) => m.id == target.id).isFlagged, isFalse);

      await c
          .read(messagesProvider(kUnifiedInboxId).notifier)
          .setFlagged(target.id, true);

      final real = await c.read(messagesProvider(target.folderId).future);
      expect(real.firstWhere((m) => m.id == target.id).isFlagged, isTrue);
    });

    test('a message deleted in its folder leaves the unified inbox', () async {
      final c = container();
      await c.read(foldersProvider.future);
      c.listen(messagesProvider(kUnifiedInboxId), (_, _) {});
      final unified = await c.read(messagesProvider(kUnifiedInboxId).future);
      final target = unified.first;
      final real = await c.read(messagesProvider(target.folderId).future);
      expect(real.any((m) => m.id == target.id), isTrue);

      await c.read(messagesProvider(target.folderId).notifier).delete([
        target.id,
      ]);

      final after = await c.read(messagesProvider(kUnifiedInboxId).future);
      expect(after.any((m) => m.id == target.id), isFalse);
    });

    test('a selection with one refused puts back that one alone', () async {
      final engine = _RefusesOne();
      final c = container(engine: engine);
      await c.read(foldersProvider.future);
      const folderId = 'acct-personal:INBOX';
      final list = await c.read(messagesProvider(folderId).future);
      final unread = [for (final m in list) if (!m.isRead) m.id].take(3).toList();
      expect(unread, hasLength(3));
      engine.refused = unread[1];
      final unreadBefore = c.read(folderIndexProvider)[folderId]!.unreadCount;

      await expectLater(
        c.read(messagesProvider(folderId).notifier).setMessagesRead(unread, true),
        throwsA(isA<PartialFlagChange>()
            .having((p) => p.failed, 'failed', [unread[1]])),
      );

      final now = {
        for (final m in c.read(messagesProvider(folderId)).value!) m.id: m,
      };
      expect([for (final id in unread) now[id]!.isRead], [true, false, true]);
      expect(c.read(folderIndexProvider)[folderId]!.unreadCount,
          unreadBefore - 2);
    });

    test('a selection the server refuses fails only for what it would change',
        () async {
      // Marking read a selection with some read already, offline, said all
      // of them had failed.
      final c = container(engine: _RefusingEngine());
      await c.read(foldersProvider.future);
      const folderId = 'acct-personal:INBOX';
      final list = await c.read(messagesProvider(folderId).future);
      final read = list.firstWhere((m) => m.isRead).id;
      final unread = [for (final m in list) if (!m.isRead) m.id].take(2).toList();

      await expectLater(
        c
            .read(messagesProvider(folderId).notifier)
            .setMessagesRead([read, ...unread], true),
        throwsA(isA<PartialFlagChange>()
            .having((p) => p.failed, 'failed', unorderedEquals(unread))
            .having((p) => p.cause, 'cause', isA<ConnectionFailed>())),
      );
      final now = c.read(messagesProvider(folderId)).value!;
      expect(now.where((m) => unread.contains(m.id) && m.isRead), isEmpty);
    });

    test('a no-op change does not touch the engine', () async {
      final c = container(engine: _RefusingEngine());
      await c.read(foldersProvider.future);
      const folderId = 'acct-personal:INBOX';
      final list = await c.read(messagesProvider(folderId).future);
      final alreadyRead = list.firstWhere((m) => m.isRead);
      // Would throw if it reached the refusing engine.
      await c
          .read(messagesProvider(folderId).notifier)
          .setRead(alreadyRead.id, true);
    });
  });

  group('reading pane', () {
    Widget app() => const ProviderScope(child: MaterialApp(home: AppShell()));

    void wide(WidgetTester tester) {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    testWidgets('opening an unread message marks it read', (tester) async {
      wide(tester);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();

      final tiles = find.byType(MessageTile);
      final unreadTile = tiles.evaluate().firstWhere(
          (e) => !(e.widget as MessageTile).message.isRead);
      final id = (unreadTile.widget as MessageTile).message.id;

      await tester.tap(find.byWidget(unreadTile.widget));
      await tester.pumpAndSettle();

      final refreshed = tester
          .widgetList<MessageTile>(tiles)
          .firstWhere((t) => t.message.id == id);
      expect(refreshed.message.isRead, isTrue);
      expect(find.byTooltip('Mark as unread'), findsOneWidget);
    });

    testWidgets('mark as unread and flag toggle from the pane', (tester) async {
      wide(tester);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();

      await tester.tap(find.byType(MessageTile).first);
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Mark as unread'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Mark as read'), findsOneWidget);

      // In the pane: every row in the list has a flag of its own now.
      Finder inPane(String tooltip) => find.descendant(
            of: find.byType(ReadingPane),
            matching: find.byTooltip(tooltip),
          );
      final wasFlagged = inPane('Remove flag').evaluate().isNotEmpty;
      await tester.tap(inPane(wasFlagged ? 'Remove flag' : 'Flag'));
      await tester.pumpAndSettle();
      expect(inPane(wasFlagged ? 'Flag' : 'Remove flag'), findsOneWidget);
    });
  });

  test('sample data has unread mail to exercise this with', () async {
    final engine = SampleMailEngine();
    await engine.loadAccounts();
    await engine.loadFolders('acct-personal');
    final inbox = await engine.loadMessages('acct-personal:INBOX');
    expect(inbox.any((m) => !m.isRead), isTrue);
    final folders = await engine.loadFolders('acct-personal');
    expect(folders.firstWhere((f) => f.role == FolderRole.inbox).unreadCount,
        greaterThan(0));
  });
}

/// The sample engine, refusing to change one message.
class _RefusesOne extends SampleMailEngine {
  String? refused;

  @override
  Future<void> setRead(String messageId, bool isRead) async {
    if (messageId == refused) throw const ConnectionFailed('the server said no');
    await super.setRead(messageId, isRead);
  }
}

import 'dart:async';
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
import 'package:myemail/state/providers.dart';
import 'package:myemail/ui/accounts/add_account_screen.dart';
import 'package:myemail/ui/shell/app_shell.dart';

/// An engine that starts with no accounts, as on first run.
class _EmptyEngine implements MailEngine {
  final _inner = SampleMailEngine();
  final List<Account> _accounts = [];

  /// Answer every sign-in as a server with the wrong password would.
  bool refuse = false;

  /// Every secret it was handed, as it arrived.
  final secrets = <String>[];

  /// When set, a sign-in waits for it before answering.
  Future<void>? answerWhen;

  @override
  Future<List<Account>> loadAccounts() async => List.of(_accounts);

  @override
  Future<void> reorderAccounts(List<String> accountIds) async {
    final ordered = accountsInOrder(_accounts, accountIds);
    _accounts
      ..clear()
      ..addAll(ordered);
  }

  @override
  Future<Account> addAccount({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required String secret,
  }) async {
    secrets.add(secret);
    await answerWhen;
    if (refuse) {
      throw const AuthenticationFailed(
        'Gmail did not accept that app password.',
      );
    }
    final a = await _inner.addAccount(
      displayName: displayName,
      emailAddress: emailAddress,
      provider: provider,
      secret: secret,
    );
    _accounts.add(a);
    return a;
  }

  @override
  Future<Account> addOAuthAccount({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required OAuthToken token,
    String? signedInAs,
  }) async {
    final a = await _inner.addOAuthAccount(
      displayName: displayName,
      emailAddress: emailAddress,
      provider: provider,
      token: token,
      signedInAs: signedInAs,
    );
    _accounts.add(a);
    return a;
  }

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
        accountId: accountId,
        token: token,
        signedInAs: signedInAs,
      );

  @override
  Future<void> removeAccount(String accountId) async {
    _accounts.removeWhere((a) => a.id == accountId);
    await _inner.removeAccount(accountId);
  }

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
  Future<List<MailMessage>> loadMessages(
    String folderId, {
    int offset = 0,
    int limit = 50,
  }) =>
      _inner.loadMessages(folderId, offset: offset, limit: limit);

  @override
  Future<List<MailMessage>> cachedMessages(
    String folderId, {
    int offset = 0,
    int limit = 50,
  }) =>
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
  Future<void> setRead(String messageId, bool isRead) =>
      _inner.setRead(messageId, isRead);

  @override
  Future<void> setFlagged(String messageId, bool isFlagged) =>
      _inner.setFlagged(messageId, isFlagged);

  @override
  Future<void> setMessagesRead(List<String> messageIds, bool isRead) =>
      _inner.setMessagesRead(messageIds, isRead);

  @override
  Future<void> setMessagesFlagged(List<String> messageIds, bool isFlagged) =>
      _inner.setMessagesFlagged(messageIds, isFlagged);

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
  group('sample engine accounts', () {
    test('an empty password is refused like a server would', () async {
      final engine = SampleMailEngine();
      expect(
        () => engine.addAccount(
          displayName: 'x',
          emailAddress: 'x@example.com',
          provider: MailProvider.gmail,
          secret: '   ',
        ),
        throwsA(isA<AuthenticationFailed>()),
      );
    });

    test('a new account gets the standard Gmail folders, empty', () async {
      final engine = SampleMailEngine();
      final a = await engine.addAccount(
        displayName: 'Work',
        emailAddress: 'work@example.com',
        provider: MailProvider.gmail,
        secret: 'abcdabcdabcdabcd',
      );
      expect((await engine.loadAccounts()).map((x) => x.id), contains(a.id));
      final folders = await engine.loadFolders(a.id);
      expect(folders.map((f) => f.role).toSet(), {
        FolderRole.inbox,
        FolderRole.drafts,
        FolderRole.sent,
        FolderRole.deleted,
        FolderRole.junk,
        FolderRole.archive,
      });
      expect(folders.every((f) => f.totalCount == 0), isTrue);
    });

    test('the same address twice is refused', () async {
      final engine = SampleMailEngine();
      expect(
        () => engine.addAccount(
          displayName: 'dup',
          emailAddress: 'personal@example.com',
          provider: MailProvider.gmail,
          secret: 'abcd',
        ),
        throwsA(isA<AuthenticationFailed>()),
      );
    });

    test('removing an account drops its folders', () async {
      final engine = SampleMailEngine();
      await engine.removeAccount('acct-side');
      expect((await engine.loadAccounts()).map((a) => a.id),
          isNot(contains('acct-side')));
      expect(await engine.loadFolders('acct-side'), isEmpty);
    });
  });

  group('Accounts notifier', () {
    test('adding an account makes its folders appear', () async {
      final c = ProviderContainer();
      addTearDown(c.dispose);
      await c.read(foldersProvider.future);
      expect(c.read(foldersProvider).value, hasLength(2));

      await c.read(accountsProvider.notifier).add(
            displayName: 'Work',
            emailAddress: 'work@example.com',
            provider: MailProvider.gmail,
            secret: 'abcdabcdabcdabcd',
          );
      // foldersProvider watches accounts, so it rebuilds.
      await c.read(foldersProvider.future);
      expect(c.read(foldersProvider).value, hasLength(3));
    });
  });

  group('add account screen', () {
    Widget app(MailEngine engine) => ProviderScope(
          overrides: [mailEngineProvider.overrideWithValue(engine)],
          child: const MaterialApp(home: AppShell()),
        );

    testWidgets('first run shows the welcome form instead of the tree',
        (tester) async {
      // Tall enough for the whole form: Google sign-in sits above the
      // app-password fields now, and the Sign in button below both.
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(app(_EmptyEngine()));
      await tester.pumpAndSettle();

      expect(find.text('Welcome to MyEmail'), findsOneWidget);
      expect(find.text('Search folders'), findsNothing);
    });

    testWidgets('a blank password is caught before the server is asked',
        (tester) async {
      final engine = _EmptyEngine();
      // Tall enough for the whole form: Google sign-in sits above the
      // app-password fields now, and the Sign in button below both.
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(app(engine));
      await tester.pumpAndSettle();

      await tester.enterText(
          find.widgetWithText(TextFormField, 'Gmail address'), 'me@example.com');
      await tester.enterText(
          find.widgetWithText(TextFormField, 'App password'), '   ');
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();

      expect(find.text('Enter the app password.'), findsOneWidget);
      expect(engine.secrets, isEmpty);
    });

    testWidgets('a refused password shows the server message inline',
        (tester) async {
      // The blank one above never reached the server, so what the form does
      // when the server says no was never seen.
      final engine = _EmptyEngine()..refuse = true;
      // Tall enough for the whole form: Google sign-in sits above the
      // app-password fields now, and the Sign in button below both.
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(app(engine));
      await tester.pumpAndSettle();

      await tester.enterText(
          find.widgetWithText(TextFormField, 'Gmail address'), 'me@example.com');
      await tester.enterText(find.widgetWithText(TextFormField, 'App password'),
          'abcd efgh ijkl mnop');
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();

      expect(find.byType(AddAccountScreen), findsOneWidget);
      expect(find.textContaining('did not accept that app password'),
          findsWidgets);
      expect(await engine.loadAccounts(), isEmpty);
    });

    testWidgets('leaving before a refused sign-in comes back is quiet',
        (tester) async {
      // The refusal was put on a screen already closed, and setState there
      // threw an uncaught error.
      final answer = Completer<void>();
      final engine = _EmptyEngine()
        ..refuse = true
        ..answerWhen = answer.future;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [mailEngineProvider.overrideWithValue(engine)],
          child: MaterialApp(
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const AddAccountScreen(),
                  ),
                ),
                child: const Text('add'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('add'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.widgetWithText(TextFormField, 'Gmail address'), 'me@example.com');
      await tester.enterText(find.widgetWithText(TextFormField, 'App password'),
          'abcd efgh ijkl mnop');
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pump();

      await tester.pageBack();
      await tester.pumpAndSettle();
      answer.complete();
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('add'), findsOneWidget);
    });

    testWidgets('signing in adds the account and lands in the tree',
        (tester) async {
      final engine = _EmptyEngine();
      // Tall enough for the whole form: Google sign-in sits above the
      // app-password fields now, and the Sign in button below both.
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(app(engine));
      await tester.pumpAndSettle();

      await tester.enterText(
          find.widgetWithText(TextFormField, 'Gmail address'), 'me@example.com');
      await tester.enterText(find.widgetWithText(TextFormField, 'App password'),
          'abcd efgh ijkl mnop');
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();

      // Google shows it in groups of four; the groups are not the password.
      expect(engine.secrets, ['abcdefghijklmnop']);
      expect(find.text('Welcome to MyEmail'), findsNothing);
      expect(find.byType(AddAccountScreen), findsNothing);

      // 800dp: the tree is a pane, so no drawer to open.
      expect(find.text('ME'), findsOneWidget,
          reason: 'display name defaults to the local part, shown uppercased');
      expect(find.text('Inbox'), findsWidgets);
    });

    testWidgets('Settings, Accounts, Add reaches the add-account screen',
        (tester) async {
      await tester.pumpWidget(
        const ProviderScope(child: MaterialApp(home: AppShell())),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Accounts').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();

      expect(find.byType(AddAccountScreen), findsOneWidget);
    });
  });
}

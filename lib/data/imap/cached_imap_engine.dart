import 'dart:async';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:collection/collection.dart';
import 'package:enough_mail/enough_mail.dart' as em;
import 'package:http/http.dart' as http;

import '../../domain/account.dart';
import '../../domain/password_expiry.dart';
import '../../domain/account_colours.dart';
import '../../domain/folder_role.dart';
import '../../domain/mail_credentials.dart';
import '../../domain/mail_folder.dart';
import '../../domain/address_suggestions.dart';
import '../../domain/calendar_event.dart';
import '../../domain/calendar_invite.dart';
import '../../domain/calendar_meeting.dart';
import '../../domain/mail_attachment.dart';
import '../../domain/mail_message.dart';
import '../../domain/sender_blocks.dart';
import '../../domain/meeting.dart';
import '../../domain/meeting_links.dart' show withLinksKept;
import '../../domain/meeting_repeat.dart';
import '../../domain/message_move.dart';
import '../../domain/draft.dart';
import '../../domain/error_report.dart' show NeedsSignIn, ReadableError;
import '../../domain/pending_change.dart';
import '../account_store.dart';
import '../auth/google_oauth.dart';
import '../auth/google_oauth_config.dart';
import '../auth/microsoft_oauth.dart';
import '../auth/oauth_config.dart';
import '../auth/oauth_token.dart';
import '../auth/oauth_token_repository.dart';
import '../cache/cache_store.dart';
import '../cache/folder_sync.dart';
import '../calendar/account_calendar.dart';
import '../calendar/sheet_calendar.dart';
import '../contacts/account_people.dart';
import '../contacts/contact_sync.dart';
import '../contacts/contact_sync_store.dart';
import '../compose/graph_sender.dart';
import '../compose/mime_parts.dart' show draftOnlyHeaders;
import '../compose/send_timing.dart';
import '../compose/smtp_sender.dart';
import '../compose/thread_index.dart';
import '../compose/reply_draft.dart' show escapeHtml;
import '../auth/token_identity.dart';
import '../credential_store.dart';
import '../folder_list_store.dart';
import '../graph/graph_id_map.dart';
import '../graph/graph_mail_api.dart';
import '../graph/graph_profile_api.dart';
import '../graph/graph_settings_api.dart';
import '../graph/graph_transport.dart';
import '../graph/well_known_folder_store.dart';
import '../mailbox_settings/gmail_settings_api.dart';
import '../mailbox_settings/server_settings.dart';
import '../mail_engine.dart';
import 'enough_mail_transport.dart';
import 'imap_mapping.dart';
import 'imap_transport.dart';

/// The engine that ships: an [ImapTransport] per account, a [FolderSync] per
/// account keeping the [CacheStore] current, and reads served from the cache.
///
/// If the server cannot be reached, the folder list, message lists and
/// bodies still come from whatever was cached, so the app opens and is
/// readable offline.
class CachedImapEngine
    implements
        MailEngine,
        PagesOlderMail,
        KeepsChangesForLater,
        SaysWhatWoke,
        SaysMeetingMailArrived,
        FindsByMessageId,
        ReadsMeetingRepeat,
        ChangesOwnCopy,
        HearsChangesElsewhere {
  CachedImapEngine({
    required this.accountStore,
    required this.credentialStore,
    required this.cache,
    FolderListStore? folderLists,
    WellKnownFolderStore? wellKnownFolders,
    OAuthTokenRepository? oauthTokens,
    this.graphIdMap,
    ContactSyncStore? contactSyncStore,
    this.contactSyncDeviceId,
    this.contactSyncHttpClient,
    ImapTransport Function(Account account, MailCredentials credentials)?
        transportFactory,
    this.senderFactory,
    this.graphSenderFactory,
    this.onMessagesHandled,
    this.senderBlocks,
    this.onChangesWaiting,
    DateTime Function()? clock,
  })  : folderLists = folderLists ?? MemoryFolderListStore(),
        wellKnownFolders = wellKnownFolders ?? MemoryWellKnownFolderStore(),
        contactSyncStore = contactSyncStore ?? MemoryContactSyncStore(),
        _injectedOAuthTokens = oauthTokens,
        _injectedTransportFactory = transportFactory,
        _clock = clock ?? DateTime.now;

  final AccountStore accountStore;
  final CredentialStore credentialStore;
  final CacheStore cache;
  final FolderListStore folderLists;

  /// Which folder is the Inbox and the rest on each Microsoft account, kept
  /// between listings and between runs; see GraphTransport.listFolders. In
  /// memory where none is given, as in most tests.
  final WellKnownFolderStore wellKnownFolders;

  /// The blocked senders as they stand, read as each Inbox syncs: new mail
  /// from one of them goes to Junk as it arrives. Null where nothing is
  /// blocked, as in most tests.
  final SenderBlocks Function()? senderBlocks;
  /// Supplied by tests, which hand back an in-memory server. Null in the app,
  /// where [_buildTransport] chooses by provider.
  final ImapTransport Function(Account account, MailCredentials credentials)?
      _injectedTransportFactory;

  ImapTransport _transportFactory(
    Account account,
    MailCredentials credentials,
  ) =>
      _injectedTransportFactory?.call(account, credentials) ??
      _buildTransport(account, credentials);

  /// How to build the SMTP sender. Public and named, so a test can supply one
  /// that sends nothing: it was private, which made the seam unreachable from
  /// outside this library and left the send path opening a real socket in any
  /// test that touched it.
  final SmtpSender Function(Account account, MailCredentials credentials)?
      senderFactory;

  /// The same seam for the Graph route, so a test can prove a Microsoft
  /// account sends that way without a network.
  final GraphSender Function(Account account, MailCredentials credentials)?
      graphSenderFactory;

  final OAuthTokenRepository? _injectedOAuthTokens;

  /// Told when messages are read, moved or deleted through this engine, so
  /// the app can take their new-mail notifications down. A notification
  /// left up for mail already dealt with has buttons that no longer work:
  /// Delete says it failed, and a tap opens a message that has gone.
  ///
  /// Given a test rather than a list, because marking a folder read or
  /// emptying it names no messages.
  final void Function(bool Function(String messageId) handled)?
      onMessagesHandled;

  void _handled(bool Function(String messageId) which) {
    try {
      onMessagesHandled?.call(which);
    } catch (e) {
      debugPrint('[myemail] could not take notifications down: $e');
    }
  }

  static bool Function(String messageId) _inFolder(String folderId) =>
      (messageId) => messageId.startsWith('$folderId#') &&
          !messageId.substring(folderId.length + 1).contains('#');

  static bool Function(String messageId) _uidsIn(
    String folderId,
    Iterable<int> uids,
  ) {
    final ids = {for (final uid in uids) MailMessage.idFor(folderId, uid)};
    return ids.contains;
  }

  /// Where Graph message numbering is remembered. Null on a build with no
  /// database behind it — the browser preview, and the tests that do not
  /// exercise a Microsoft account — in which case an in-memory one is used
  /// and the numbering lasts as long as the process.
  final GraphIdMap? graphIdMap;

  /// What contact sync keeps between runs: its pairs, links, creates in
  /// flight, Needs a look and bin. In memory where no database is given,
  /// as [graphIdMap] is, and then forgotten at every restart, so the app
  /// passes the database's.
  final ContactSyncStore contactSyncStore;

  /// This device's own id for contact sync's claim, kept where the app
  /// keeps it (`ContactSync.deviceIdIn`). Null in tests and in a second
  /// isolate, which never syncs contacts: a random one per engine.
  final Future<String> Function()? contactSyncDeviceId;

  /// Tests' way to the fake contact servers. Null in the app.
  final http.Client? contactSyncHttpClient;

  /// Contact sync's runner, the engine's for its life rather than a
  /// screen's, since settings screens close when the app is put away.
  late final ContactSync _contactSync = ContactSync(
    store: contactSyncStore,
    accounts: accountStore.read,
    accessToken: oauthTokens.accessToken,
    deviceId: contactSyncDeviceId,
    httpClient: contactSyncHttpClient,
    clock: _clock,
  );

  /// Late so the default can see [credentialStore], which an initializer list
  /// cannot.
  late final OAuthTokenRepository oauthTokens = _injectedOAuthTokens ??
      OAuthTokenRepository(
        credentialStore: credentialStore,
        oauthClient: (accountId) => switch (_providerFor(accountId)) {
          MailProvider.gmail => GoogleOAuth(
              clientId: googleClientId,
              clientSecret: googleClientSecret,
            ),
          MailProvider.outlook => MicrosoftOAuth(clientId: microsoftClientId),
        },
      );

  final Map<String, ImapTransport> _transports = {};

  /// Connections being made, for [_transport] to hand to a second caller.
  final Map<String, Future<ImapTransport>> _opening = {};
  final Map<String, FolderSync> _syncs = {};

  /// The folders being synced behind a move into them, by folder id, and
  /// those a move has landed in again since: see [_syncBehind].
  final Map<String, Future<void>> _landing = {};
  final Set<String> _landedAgain = {};

  late final GraphIdMap _graphIds = graphIdMap ?? MemoryGraphIdMap();

  /// Which wire to use for an account.
  ///
  /// Microsoft accounts go over Graph. IMAP would be the smaller change, and
  /// it is not an option: Microsoft counts IMAP as legacy authentication,
  /// switches it off by default on new tenants, and blocks it outright
  /// wherever security defaults are on — which is every new tenant. A work
  /// mailbox often cannot be reached over IMAP at all, and no amount of
  /// client-side care changes that.
  ///
  /// Gmail stays on IMAP, where an app password works and IDLE gives real
  /// push that Graph has no equivalent of on a device with no public address.
  ImapTransport _buildTransport(Account account, MailCredentials credentials) {
    if (account.provider == MailProvider.outlook &&
        credentials is OAuthCredentials) {
      return GraphTransport(
        accountId: account.id,
        idMap: _graphIds,
        wellKnownFolders: wellKnownFolders,
        clock: _clock,
        api: GraphMailApi(
          accessToken: ({bool force = false}) =>
              _tokenFor(account, force: force),
          mailbox: account.isShared ? account.emailAddress : null,
        ),
      );
    }
    return EnoughMailTransport(
      host: imapHostFor(account.provider),
      user: account.emailAddress,
      credentials: credentials,
    );
  }

  static String imapHostFor(MailProvider provider) => switch (provider) {
        MailProvider.gmail => 'imap.gmail.com',
        MailProvider.outlook => 'outlook.office365.com',
      };

  /// An id no existing account holds.
  ///
  /// The clock alone is not enough. Two accounts added in the same
  /// millisecond get the same id, and everything downstream is keyed on it:
  /// the secret in the Keystore, the cached folders and messages, the
  /// notification watermarks. Adding a second mailbox immediately after the
  /// first would have silently shared all of it with the first.
  static String _newAccountId(Set<String> taken) {
    final stamp = DateTime.now().toUtc().millisecondsSinceEpoch.toRadixString(36);
    var id = 'acct-$stamp';
    var suffix = 1;
    while (taken.contains(id)) {
      id = 'acct-$stamp-$suffix';
      suffix++;
    }
    return id;
  }

  // --- accounts --------------------------------------------------------------

  @override
  Future<List<Account>> loadAccounts() async => accountStore.read();

  @override
  Future<Account> addAccount({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required String secret,
  }) =>
      _add(
        displayName: displayName,
        emailAddress: emailAddress,
        provider: provider,
        authMethod: AuthMethod.appPassword,
        credentials: PasswordCredentials(secret),
        storedSecret: secret,
      );

  @override
  /// Finish an OAuth sign-in by turning its token into an account.
  ///
  /// [emailAddress] is what the person typed, and nothing on the way to
  /// Graph checks it: every request goes to /me, which is whoever signed in.
  /// (Over IMAP the XOAUTH2 handshake sent the address with the token and
  /// the server refused a mismatch; that is gone.) So the token is read
  /// instead: see [TokenIdentity]. Without it, picking the wrong account on
  /// the sign-in page made an account that showed one mailbox under
  /// another's address.
  Future<Account> addOAuthAccount({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required OAuthToken token,
    String? signedInAs,
  }) async {
    final typed = emailAddress.trim();
    final signedIn = TokenIdentity.of(token.accessToken);
    // Google names the account in its ID token, which the caller passes
    // on; a Microsoft work account names itself inside the access token.
    final address = signedInAs ?? signedIn?.address;
    if (address != null && address.toLowerCase() != typed.toLowerCase()) {
      throw AuthenticationFailed(
        'That sign-in is for $address, not $typed. Add the account as '
        '$address, or sign in as $typed.',
      );
    }
    if (signedIn != null) {
      for (final a in accountStore.read()) {
        if (a.authMethod != AuthMethod.oauth) continue;
        final theirs = OAuthToken.fromStoredJson(
          await credentialStore.readSecret(a.id),
        );
        if (theirs == null) continue;
        if (TokenIdentity.of(theirs.accessToken)?.user == signedIn.user) {
          throw AuthenticationFailed(
            'That mailbox is already set up, as ${a.emailAddress}.',
          );
        }
      }
    }
    return _add(
        displayName: displayName,
        emailAddress: emailAddress,
        provider: provider,
        authMethod: AuthMethod.oauth,
        // The probe runs before anything is stored, so the token cannot come
        // from the repository yet; it is handed over directly and only
        // written once the server has accepted it.
        credentials:
            OAuthCredentials(({bool force = false}) async => token.accessToken),
        storedSecret: token.toStoredJson(),
      );
  }

  @override
  Future<Account> addSharedMailbox({
    required String viaAccountId,
    required String emailAddress,
    required String displayName,
  }) async {
    final email = emailAddress.trim();
    final existing = accountStore.read();
    final via = existing.where((a) => a.id == viaAccountId).firstOrNull;
    if (via == null ||
        via.provider != MailProvider.outlook ||
        via.authMethod != AuthMethod.oauth ||
        via.isShared) {
      throw const AuthenticationFailed(
        'A shared mailbox is reached through a Microsoft account it is '
        'shared with.',
      );
    }
    if (existing.any((a) => a.emailAddress.toLowerCase() == email.toLowerCase())) {
      throw AuthenticationFailed('$email is already set up.');
    }
    final name = displayName.trim();
    final account = Account(
      id: _newAccountId(existing.map((a) => a.id).toSet()),
      displayName: name.isEmpty ? email.split('@').first : name,
      emailAddress: email,
      provider: MailProvider.outlook,
      authMethod: AuthMethod.oauth,
      colorValue: newAccountColours[existing.length % newAccountColours.length],
      sharedVia: via.id,
    );
    // Nothing to store first: the token is the other account's, asked for
    // with the shared-mailbox permissions by name.
    final transport = _transportFactory(account, await _credentialsFor(account));
    final List<RemoteFolder> folders;
    try {
      folders = await transport.listFolders();
    } on GraphUnavailable {
      await transport.close();
      rethrow;
    } on AuthenticationFailed {
      await transport.close();
      throw _notShared(email, via);
    } on ConnectionFailed catch (e) {
      await transport.close();
      // Graph's own refusal: no such mailbox, or not this account's to open.
      if (e.message.startsWith('Microsoft refused the request')) {
        throw _notShared(email, via);
      }
      rethrow;
    } catch (_) {
      await transport.close();
      rethrow;
    }
    await folderLists.write(account.id, folders);
    await accountStore.write([...existing, account]);
    // Kept: it asks for its token per request, as one built later would.
    _transports[account.id] = transport;
    return account;
  }

  static AuthenticationFailed _notShared(String email, Account via) =>
      AuthenticationFailed(
        '${via.emailAddress} could not open $email. Check the address, and '
        'that whoever runs that mailbox has given ${via.emailAddress} Full '
        'Access to it.',
      );

  Future<Account> _add({
    required String displayName,
    required String emailAddress,
    required MailProvider provider,
    required AuthMethod authMethod,
    required MailCredentials credentials,
    required String storedSecret,
  }) async {
    final email = emailAddress.trim();
    final existing = accountStore.read();
    if (existing.any((a) => a.emailAddress.toLowerCase() == email.toLowerCase())) {
      throw AuthenticationFailed('$email is already set up.');
    }
    final account = Account(
      id: _newAccountId(existing.map((a) => a.id).toSet()),
      displayName: displayName,
      emailAddress: email,
      provider: provider,
      authMethod: authMethod,
      colorValue: newAccountColours[existing.length % newAccountColours.length],
    );
    // The secret goes in before the probe, not after.
    //
    // A Microsoft account's transport does not take its token as a parameter:
    // it reads the stored one, because the token it needs is fetched per
    // request and refreshed as it goes. Probing before the write therefore
    // found nothing and reported a sign-in that had just succeeded as "this
    // account is not signed in" — the check failing, not the sign-in.
    //
    // Anything written here is removed again if the probe fails, so a refused
    // credential leaves nothing behind.
    await credentialStore.writeSecret(account.id, storedSecret);

    final transport = _transportFactory(account, credentials);
    final List<RemoteFolder> folders;
    try {
      folders = await transport.listFolders();
    } catch (_) {
      await credentialStore.deleteSecret(account.id);
      await transport.close();
      rethrow;
    }
    // Keep what the probe already fetched: the tree can then render, and a
    // search can pick its targets, without a second round trip.
    await folderLists.write(account.id, folders);
    await accountStore.write([...existing, account]);
    // An address contact sync knew, removed and added again: its pair
    // takes the new account and carries on.
    await _contactSync.accountAdded(account);
    // Only now, with the secret stored, is the cached transport safe to keep:
    // the OAuth one built above closes over a token that will expire, whereas
    // one built from _credentialsFor can refresh itself.
    if (authMethod == AuthMethod.oauth) {
      await transport.close();
    } else {
      _transports[account.id] = transport;
    }
    return account;
  }

  @override
  Future<Account> updateAccount({
    required String accountId,
    String? displayName,
    int? colorValue,
    String? senderName,
  }) async {
    final accounts = accountStore.read();
    final existing = accounts.where((a) => a.id == accountId).firstOrNull;
    if (existing == null) throw StateError('Unknown account $accountId');

    final trimmed = displayName?.trim();
    final updated = existing.copyWith(
      // An empty name would leave a blank heading in the tree with no way to
      // tell which mailbox it is, so it falls back rather than being stored.
      displayName: (trimmed == null || trimmed.isEmpty) ? null : trimmed,
      colorValue: colorValue,
      // Empty is a choice here rather than a mistake: it means "send under
      // the name above", which is what the field says and what every
      // account did before it existed.
      senderName: senderName?.trim(),
    );
    await accountStore.write([
      for (final a in accounts) a.id == accountId ? updated : a,
    ]);
    // No transport is rebuilt: nothing here changes how the account connects.
    return updated;
  }

  @override
  Future<void> reorderAccounts(List<String> accountIds) =>
      accountStore.write(accountsInOrder(accountStore.read(), accountIds));

  @override
  Future<void> updateAppPassword({
    required String accountId,
    required String secret,
  }) =>
      _replaceSecret(
        accountId: accountId,
        credentials: PasswordCredentials(secret),
        storedSecret: secret,
      );

  @override
  Future<void> updateOAuthToken({
    required String accountId,
    required OAuthToken token,
    String? signedInAs,
  }) async {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    // The same person as before, as far as the tokens can tell. Signing in
    // again as someone else was accepted, and the account went on showing
    // the other mailbox under its own name, mixed into its own cache.
    final stored =
        OAuthToken.fromStoredJson(await credentialStore.readSecret(accountId));
    if (stored != null &&
        !TokenIdentity.sameUser(
          TokenIdentity.of(stored.accessToken),
          TokenIdentity.of(token.accessToken),
        )) {
      throw AuthenticationFailed(
        'That sign-in is for a different Microsoft account. Sign in as '
        '${account?.emailAddress ?? 'the account being repaired'}.',
      );
    }
    // Where the sign-in names its address, it has to be this account's.
    if (signedInAs != null &&
        account != null &&
        signedInAs.trim().toLowerCase() !=
            account.emailAddress.trim().toLowerCase()) {
      throw AuthenticationFailed(
        'That sign-in is for $signedInAs, not ${account.emailAddress}. '
        'Sign in as ${account.emailAddress}.',
      );
    }
    await _replaceSecret(
      accountId: accountId,
      // As in addOAuthAccount: the probe runs before anything is stored, so
      // the token cannot come from the repository yet.
      credentials:
          OAuthCredentials(({bool force = false}) async => token.accessToken),
      storedSecret: token.toStoredJson(),
    );
    // An account that signed in with an app password until now signs in
    // with the token from here on. Written after the probe: a refused
    // sign-in leaves the account as it was, password and all.
    if (account != null && account.authMethod != AuthMethod.oauth) {
      await accountStore.write([
        for (final a in accountStore.read())
          a.id == accountId ? a.copyWith(authMethod: AuthMethod.oauth) : a,
      ]);
    }
    // What this account would not allow before, it may have allowed now.
    _people.forget(accountId);
    _contactSync.forget(accountId);
  }

  Future<void> _replaceSecret({
    required String accountId,
    required MailCredentials credentials,
    required String storedSecret,
  }) async {
    final account = accountStore
        .read()
        .where((a) => a.id == accountId)
        .firstOrNull;
    if (account == null) throw StateError('Unknown account $accountId');

    // In place first, then proved. A Microsoft account's transport reads the
    // stored secret rather than taking one, so probing before the write would
    // test the credential being replaced instead of the new one — and report
    // the new sign-in as stale, which is exactly what it was meant to fix.
    final previous = await credentialStore.readSecret(accountId);
    await credentialStore.writeSecret(accountId, storedSecret);
    // And let go of the copy held in memory, which is what the probe would
    // otherwise be handed: the old token, the very one being replaced. Its
    // refresh failed again, the probe failed, and the good new sign-in was
    // rolled back and reported as failed.
    oauthTokens.forget(accountId);

    final probe = _transportFactory(account, credentials);
    try {
      await probe.listFolders();
    } catch (_) {
      // Put back what worked, or at least what was there. Replacing a
      // credential the server refused would swap one broken sign-in for
      // another and lose the last known-good one on the way.
      oauthTokens.forget(accountId);
      if (previous == null) {
        await credentialStore.deleteSecret(accountId);
      } else {
        await credentialStore.writeSecret(accountId, previous);
      }
      rethrow;
    } finally {
      await probe.close();
    }

    // Drop the cached transport and the sync built on it. A password
    // transport closes over the secret it was built with, so keeping it would
    // mean the account carried on failing with the old password until the app
    // was restarted, which looks exactly like the fix not having worked.
    await _landedFor(accountId);
    await _transports.remove(accountId)?.close();
    _syncs.remove(accountId);
  }

  /// Whether new mail for [account] is heard as it arrives. Microsoft goes
  /// over Graph, which has no IDLE: waiting on it is a plain sleep.
  static bool hearsNewMail(Account account) =>
      !(account.provider == MailProvider.outlook &&
          account.authMethod == AuthMethod.oauth);

  /// [change], made to [accountId]'s mailbox other than through its
  /// connection's own requests: a send, or a calendar's answer, change or
  /// cancellation, which puts mail in Sent Items and may take the
  /// invitation out of the Inbox. Said to the account's Microsoft
  /// connection as it starts and as it ends, the connection read again at
  /// the end in case one was made meanwhile; see GraphTransport
  /// .listFolders.
  Future<T> _changing<T>(String accountId, Future<T> Function() change) async {
    _changedElsewhere(accountId);
    try {
      return await change();
    } finally {
      _changedElsewhere(accountId);
    }
  }

  void _changedElsewhere(String accountId) {
    if (_transports[accountId] case final GraphTransport t) {
      t.api.changedElsewhere();
    }
  }

  /// Every Microsoft account changed where this engine could not see: by
  /// the background worker's pass, or a notification's button, in another
  /// isolate. Told by the app as each says it is done.
  @override
  void changedElsewhere() {
    for (final id in _transports.keys) {
      _changedElsewhere(id);
    }
  }

  /// Let go of every account that is no longer in the account list.
  ///
  /// For an engine in another isolate than the app's, which is where an
  /// account is removed: the push worker runs for most of an hour, and went
  /// on syncing a removed account and announcing its mail, able to write its
  /// sign-in back as it refreshed.
  Future<void> releaseRemovedAccounts() async {
    final current = {for (final a in accountStore.read()) a.id};
    for (final id in {..._transports.keys, ..._syncs.keys}) {
      if (current.contains(id)) continue;
      await _landedFor(id);
      await _transports.remove(id)?.close();
      _syncs.remove(id);
      oauthTokens.forget(id);
    }
  }

  @override
  Future<void> removeAccount(String accountId) async {
    // A shared mailbox goes with the account it is reached through: nothing
    // else here can open it.
    for (final shared in [
      for (final a in accountStore.read())
        if (a.sharedVia == accountId) a,
    ]) {
      await removeAccount(shared.id);
    }
    // Contact sync first: its run stops and is waited for, then the pairs
    // naming the account are detached, keeping all they hold, so the same
    // address added again carries on where it stopped. Contacts on the
    // servers are never touched.
    await _contactSync.accountRemoved(accountId);
    await _landedFor(accountId);
    await _transports.remove(accountId)?.close();
    _syncs.remove(accountId);
    oauthTokens.forget(accountId);
    await credentialStore.deleteSecret(accountId);
    await cache.deleteAccount(accountId);
    // The numbering goes with the cache it keyed. Leaving it would hand the
    // same numbers to a different mailbox if this address were added again.
    await _graphIds.forgetAccount(accountId);
    await folderLists.delete(accountId);
    await wellKnownFolders.delete(accountId);
    await accountStore.write([
      for (final a in accountStore.read())
        if (a.id != accountId) a,
    ]);
  }

  /// Wait until any of [folderIds] has something new, or [timeout] passes.
  ///
  /// One IDLE per account, raced. When one ends, the others are called off.
  /// An IDLE holds its account's connection, and every command for that
  /// account queues behind it, so a loser left to run out its own timeout
  /// held the next pass up for as long as twenty-four minutes.
  ///
  /// A watch that fails leaves the race rather than ending it. It used to
  /// end it: an account that could not connect made every wait return at
  /// once, and push mode ran pass after pass with no pause for as long as
  /// the network was out. Only when every watch has failed does the wait
  /// end, and then after [failureBackoff], not straight away.
  ///
  /// Returns true if a server spoke. False means the timeout was reached, or
  /// no folder could be watched at all, and the caller should treat both the
  /// same way: it is simply time to sync again.
  Future<bool> awaitNewMail(
    List<String> folderIds, {
    required Duration timeout,
    Duration failureBackoff = const Duration(minutes: 1),
  }) async {
    if (folderIds.isEmpty) {
      // Nothing to watch, with push still on: after the last account is
      // removed, say. Returning at once had the live loop run pass after
      // pass with nothing to do, for as long as the worker was allowed.
      await Future<void>.delayed(timeout);
      return false;
    }
    final over = Completer<void>();
    final watches = <Future<bool>>[];
    for (final folderId in folderIds) {
      final (accountId, path) = splitFolderId(folderId);
      try {
        final t = await _transport(accountId);
        watches.add(
          t.awaitChanges(path, timeout: timeout, cancel: over.future),
        );
      } catch (_) {
        // This account cannot be watched right now. The others still can, and
        // the next ordinary pass will pick this one up.
      }
    }
    if (watches.isEmpty) {
      await Future<void>.delayed(timeout);
      return false;
    }

    final backoff = timeout < failureBackoff ? timeout : failureBackoff;
    final allFailed = Completer<bool>();
    var failed = 0;
    Future<bool> stayInRaceUnlessAllFail(Future<bool> watch) =>
        watch.catchError((Object e) {
          debugPrint('[myemail] watch failed: $e');
          if (++failed == watches.length && !allFailed.isCompleted) {
            allFailed.complete(Future<bool>.delayed(backoff, () => false));
          }
          // Never completes: this watch no longer has a say.
          return Completer<bool>().future;
        });

    // Any of them waking is reason enough to sync every account: the pass is
    // cheap against the cache and sorting out which one spoke is not.
    debugPrint('[myemail] watching ${watches.length} of ${folderIds.length} inboxes');
    final woke = await Future.any([
      for (final w in watches) stayInRaceUnlessAllFail(w),
      allFailed.future,
    ]);
    if (!over.isCompleted) over.complete();
    debugPrint('[myemail] watch ended, woke=$woke');
    return woke;
  }

  /// Drop every open connection. Not part of [MailEngine]: the app holds one
  /// engine for its whole life and has nothing to close it for. The background
  /// pass does — it runs in an isolate Android tears down afterwards, and a
  /// socket left open there is a wakelock nobody asked for.
  Future<void> close() async {
    // The syncs behind moves first: a background job closes the engine as
    // soon as its delete answers, and one carrying on after would open the
    // connection again from an isolate about to go. See [_syncBehind].
    await Future.wait([..._landing.values]);
    final open = _transports.values.toList();
    _transports.clear();
    _syncs.clear();
    for (final t in open) {
      try {
        await t.close();
      } catch (_) {
        // Already gone. Closing is best-effort by definition.
      }
    }
  }

  // --- folders ---------------------------------------------------------------

  @override
  Future<List<MailFolder>> loadFolders(String accountId) async {
    List<RemoteFolder> remote;
    try {
      final t = await _transport(accountId);
      remote = await t.listFolders();
      await folderLists.write(accountId, remote);
      // A full listing from the server: whatever is cached for a folder not
      // in it is for one deleted or renamed elsewhere, and would sit here
      // for good. Never on an empty one, which is more likely a server
      // having a bad moment than an account with no Inbox.
      if (remote.isNotEmpty) {
        await cache.pruneFolders(accountId, {for (final r in remote) r.path});
      }
    } on ConnectionFailed {
      final cached = folderLists.read(accountId);
      if (cached == null) rethrow;
      remote = cached;
    }
    return _foldersFrom(accountId, remote, await _waitingCounts(accountId));
  }

  @override
  Future<List<MailFolder>> cachedFolders(String accountId) async {
    final stored = folderLists.read(accountId);
    if (stored == null) return const [];
    return _foldersFrom(accountId, stored, await _waitingCounts(accountId));
  }

  /// The folders, with [waiting] taken off their counts: see
  /// [_waitingCounts].
  List<MailFolder> _foldersFrom(
    String accountId,
    List<RemoteFolder> remote, [
    Map<String, ({int unread, int total})> waiting = const {},
  ]) {
    final paths = {for (final r in remote) r.path};
    return [
      for (final (i, r) in remote.indexed)
        _withWaiting(
          folderFromRemote(
            accountId: accountId,
            provider: _providerFor(accountId),
            remote: r,
            allPaths: paths,
            sortIndex: i,
          ),
          waiting[r.path],
        ),
    ];
  }

  static MailFolder _withWaiting(
    MailFolder folder,
    ({int unread, int total})? change,
  ) {
    if (change == null) return folder;
    final unread = folder.unreadCount + change.unread;
    final total = folder.totalCount + change.total;
    return folder.copyWith(
      unreadCount: unread < 0 ? 0 : unread,
      totalCount: total < 0 ? 0 : total,
    );
  }

  @override
  Future<FolderRename> renameFolder(String folderId, String newName) {
    final (accountId, path) = splitFolderId(folderId);
    final cut = path.lastIndexOf('/');
    // A slash reaches here only from a Microsoft account, whose names may
    // have one; in the path it becomes a stand-in, as the listing does.
    final segment = safePathSegment(newName);
    final newPath = cut < 0 ? segment : '${path.substring(0, cut)}/$segment';
    return _relocate(accountId, path, newPath);
  }

  @override
  Future<FolderRename> moveFolder(String folderId, String? newParentId) {
    final (accountId, path) = splitFolderId(folderId);
    final name = MailFolder.nameFor(path);
    final newPath =
        newParentId == null ? name : '${splitFolderId(newParentId).$2}/$name';
    return _relocate(accountId, path, newPath);
  }

  Future<FolderRename> _relocate(
    String accountId,
    String path,
    String newPath,
  ) async {
    if (newPath == path) {
      final folders = await loadFolders(accountId);
      final same = folders.firstWhere((f) => f.path == path);
      return FolderRename(folder: same, oldId: same.id, newId: same.id);
    }
    final t = await _transport(accountId);
    final before = await t.listFolders();
    // The folder itself is left out: a change of capitals alone would find
    // it, and "receipts" could never become "Receipts".
    if (before.any((r) =>
        r.path != path && r.path.toLowerCase() == newPath.toLowerCase())) {
      throw FolderNameConflict(accountId, newPath);
    }
    await t.renameFolder(path, newPath);
    await cache.renameFolder(accountId, path, newPath);
    final folders = await loadFolders(accountId);
    final moved = folders.firstWhere(
      (f) => f.path == newPath,
      orElse: () => throw StateError('Renamed folder not listed: $newPath'),
    );
    return FolderRename(
      folder: moved,
      oldId: MailFolder.idFor(accountId, path),
      newId: moved.id,
    );
  }

  @override
  Future<void> deleteFolder(String folderId) async {
    final (accountId, path) = splitFolderId(folderId);
    await _sendWhatLeaves(accountId, path, andUnder: true);
    // As [emptyFolder] does, for each folder that goes.
    await _landedUnder(folderId);
    final t = await _transport(accountId);
    if (!t.deleteTakesSubfolders) {
      // IMAP's DELETE leaves every folder under the one it names, while the
      // dialog says they go too and the app forgets their settings and
      // cache. They came back at the top level, stripped of both. So they
      // go first, deepest first: some servers refuse to delete a folder
      // that still has any.
      final below = [
        for (final f in await t.listFolders())
          if (f.path.startsWith('$path/')) f.path,
      ]..sort((a, b) =>
          '/'.allMatches(b).length.compareTo('/'.allMatches(a).length));
      for (final child in below) {
        await t.deleteFolder(child);
      }
    }
    await t.deleteFolder(path);
    await cache.deleteFolder(accountId, path);
  }

  @override
  Future<MailFolder> createFolder({
    required String accountId,
    required String name,
    String? parentId,
  }) async {
    // See renameFolder for the slash.
    final segment = safePathSegment(name);
    final path =
        parentId == null ? segment : '${splitFolderId(parentId).$2}/$segment';
    final t = await _transport(accountId);
    final before = await t.listFolders();
    if (before.any((r) => r.path.toLowerCase() == path.toLowerCase())) {
      throw FolderNameConflict(accountId, path);
    }
    await t.createFolder(path);
    final folders = await loadFolders(accountId);
    return folders.firstWhere(
      (f) => f.path == path,
      orElse: () => throw StateError('Created folder not listed: $path'),
    );
  }

  @override
  Future<void> markAllRead(String folderId) async {
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    await t.storeFlagOnAll(path, flag: MessageFlag.seen, set: true);
    // Done after them: a read or unread waiting for this folder would,
    // when it went, undo it for its message.
    await _dropWaiting(accountId, path, (c) => c.kind == PendingKind.read);
    // The flag sweep on the next sync brings the cache in line: all of it,
    // not only the newest rows a sync otherwise keeps up to date.
    await _sync(accountId, t).sync(
      path,
      reach: await cache.countMessages(accountId, path),
    );
    _handled(_inFolder(folderId));
  }

  @override
  Future<void> emptyFolder(String folderId) async {
    final (accountId, path) = splitFolderId(folderId);
    await _sendWhatLeaves(accountId, path);
    // A delete just sent there starts a sync of this very folder, which
    // would write its rows back after the cache is cleared. See
    // [_beforeMovingOut].
    await _landed(folderId);
    final t = await _transport(accountId);
    await t.storeFlagOnAll(path, flag: MessageFlag.deleted, set: true);
    await t.expunge(path);
    await cache.clearFolder(accountId, path);
    // Every message the changes waiting here were about is gone.
    await _dropWaiting(accountId, path, (_) => true);
    _handled(_inFolder(folderId));
  }

  /// Before [path] is emptied, or deleted with every folder in it
  /// ([andUnder]): what is waiting for the account sent, held for its Undo
  /// or not. Mail moved out of it that has not gone yet is still in it on
  /// the server, and went for good with the rest, while the list showed it
  /// moved and the move that would have saved it was dropped. Where any of
  /// it is still waiting after the send, or what is waiting cannot be
  /// read, this throws, and nothing is deleted or dropped. Mail on its way
  /// in goes first, as it would have with the server answering at once.
  ///
  /// A sender already part way through the account's changes keeps them:
  /// none is sent twice, and what it holds is still waiting here.
  Future<void> _sendWhatLeaves(
    String accountId,
    String path, {
    bool andUnder = false,
  }) async {
    bool inside(String p) => p == path || (andUnder && p.startsWith('$path/'));
    await _sendWaiting(evenJustMade: true, accountId: accountId);
    for (final c in await cache.readPending(accountId: accountId)) {
      if (c.kind.removes && inside(c.path) && !inside(c.toPath ?? c.path)) {
        throw const ConnectionFailed(
          'Mail moved out of this folder has not synced yet, so nothing was '
          'deleted. Try again in a moment.',
        );
      }
    }
  }

  /// The changes waiting for [path] that [which] picks, dropped: something
  /// done since has made them pointless. Best-effort; one left goes, and
  /// finds nothing to do.
  Future<void> _dropWaiting(
    String accountId,
    String path,
    bool Function(PendingChange c) which,
  ) async {
    try {
      await cache.dropPending([
        for (final c in await cache.readPending(accountId: accountId))
          if (c.path == path && which(c)) c.id,
      ]);
    } catch (e) {
      debugPrint('[myemail] changes waiting for $path not dropped: $e');
    }
  }

  // --- messages --------------------------------------------------------------

  @override
  Future<List<MailMessage>> loadMessages(
    String folderId, {
    int offset = 0,
    int limit = 50,
  }) async {
    final (accountId, path) = splitFolderId(folderId);
    // A sync behind a move into this folder first, rather than a second
    // sync beside it: on Graph both looked back across the whole cache.
    // After it, this one finds the landed mail cached and need not.
    await _landed(folderId);
    try {
      final t = await _transport(accountId);
      final sync = _sync(accountId, t);
      // As deep as the list asks for, so that what it shows is up to date.
      final result = await sync.sync(path, reach: offset + limit);
      await _junkBlocked(accountId, t, path, result.arrived);
      await _sayMeetingMail(accountId, path, result.arrived);
      await sync.ensureCached(path, offset + limit, synced: true);
    } on ConnectionFailed catch (e) {
      // Offline: whatever is cached is what there is.
      debugPrint('[myemail] sync $path failed, showing what is cached: $e');
    }
    return cachedMessages(folderId, offset: offset, limit: limit);
  }

  /// Only the page: the rows the device lacks are fetched, and nothing is
  /// synced. With no connection, whatever is cached is what there is.
  @override
  Future<List<MailMessage>> olderMessages(
    String folderId, {
    int limit = 50,
  }) async {
    final (accountId, path) = splitFolderId(folderId);
    try {
      final t = await _transport(accountId);
      await _sync(accountId, t).ensureCached(path, limit);
    } on ConnectionFailed catch (e) {
      debugPrint('[myemail] older mail in $path not fetched: $e');
    }
    return cachedMessages(folderId, limit: limit);
  }

  /// As the cache has the folder, with the changes waiting for its server
  /// laid over it: no message on its way out, and each marked as asked.
  /// See [KeepsChangesForLater].
  @override
  Future<List<MailMessage>> cachedMessages(
    String folderId, {
    int offset = 0,
    int limit = 50,
  }) async {
    final (accountId, path) = splitFolderId(folderId);
    final waiting = await _overlay(accountId);
    final hidden = waiting.hiddenIn(path);
    // Read past the messages on their way out, which can be anywhere in the
    // folder, so the page is still the page asked for.
    final rows = hidden == 0
        ? await cache.readMessages(accountId, path, offset: offset, limit: limit)
        : [
            for (final r in await cache.readMessages(
              accountId,
              path,
              limit: offset + limit + hidden,
            ))
              if (!waiting.hides(path, r.uid, r.messageId)) r,
          ].skip(offset).take(limit);
    return [
      for (final r in rows)
        _laidOver(waiting, path, r)
            .toMailMessage(accountId: accountId, folderId: folderId),
    ];
  }

  @override
  Future<MailMessage?> cachedMessage(String messageId) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final row = await cache.readMessage(accountId, path, uid);
    if (row == null) return null;
    return _laidOver(await _overlay(accountId), path, row)
        .toMailMessage(accountId: accountId, folderId: folderId);
  }

  @override
  Future<MailBody> loadMessageBody(String messageId) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final cached = await cachedBody(cache, accountId, path, uid);
    if (cached != null) return cached;
    final t = await _transport(accountId);
    return _sync(accountId, t).body(path, uid);
  }

  @override
  Future<List<AddressSuggestion>> recentAddresses() => cache.addressHistory(
        mine: {
          for (final a in accountStore.read())
            a.emailAddress.trim().toLowerCase(),
        },
        now: DateTime.now(),
      );

  /// The accounts' address books online, held for the engine's life: which
  /// accounts have not allowed a search is remembered there, and recent
  /// answers.
  late final AccountPeople _people = AccountPeople(
    accessToken: oauthTokens.accessToken,
    accounts: accountStore.read,
  );

  @override
  Future<List<AddressSuggestion>> searchPeople(String query) =>
      _people.search(query);

  @override
  Future<void> warmPeopleSearch() => _people.warm();

  @override
  Future<PeopleSearchAccess> peopleSearchAccess(String accountId) async {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    if (account == null) {
      return const PeopleSearchAccess(PeopleSearchState.notPossible);
    }
    return _people.access(account);
  }

  @override
  ContactSyncService get contactSync => _contactSync;

  @override
  Future<PasswordAge> passwordAge(String accountId) async {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    if (account == null ||
        account.provider != MailProvider.outlook ||
        account.authMethod != AuthMethod.oauth ||
        account.isShared) {
      return PasswordAge.unknown;
    }
    final api = GraphProfileApi(
      accessToken: ({bool force = false}) => oauthTokens.accessToken(
        accountId,
        force: force,
        scopes: MicrosoftOAuth.profileScopes,
      ),
    );
    try {
      return await api.passwordAge();
    } catch (e) {
      debugPrint('[myemail] password date not read: ${e.runtimeType}: $e');
      rethrow;
    } finally {
      api.close();
    }
  }

  @override
  Future<void> respondToInvite(
    String messageId,
    CalendarInvite invite,
    InviteResponse response, {
    String note = '',
    bool send = true,
    TimeSpan? proposal,
  }) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    // A shared mailbox's calendar is not reached here (that would be
    // Calendars.ReadWrite.Shared): its answer goes by mail, from it.
    final shared = accountStore
            .read()
            .where((a) => a.id == accountId)
            .firstOrNull
            ?.isShared ??
        false;
    // Not by UID for one occurrence of a series: the UID is the series',
    // and the event it finds is the whole series.
    if (!shared &&
        await t.respondToInvite(
          path,
          uid,
          response,
          iCalUid: invite.recurrenceId == null ? invite.uid : null,
          note: note,
          send: send,
          proposal: proposal,
        )) {
      return;
    }
    if (proposal != null) {
      throw const SendFailed(
        'A new time can be proposed only from a Microsoft account.',
      );
    }
    // Do Not Send a Response: the answer on the account's calendar alone,
    // which for Gmail is where Google put the invitation. Over mail, an
    // answer the organiser is not sent is no answer at all.
    if (!send) {
      if (!canAnswerQuietly(accountId)) {
        throw const SendFailed(
          'This account answers by mail, so the organiser has to be sent '
          'the response.',
        );
      }
      final account = _accountFor(accountId);
      String? linked;
      if (account.provider == MailProvider.outlook) {
        try {
          linked = await t.linkedEventId(path, uid);
        } catch (_) {
          linked = null;
        }
      }
      if (await _calendars.answerQuietly(
        account,
        invite,
        response,
        linkedEventId: linked,
      )) {
        return;
      }
      throw const SendFailed(
        "It isn't on your calendar, so it can only be answered by sending "
        'the response.',
      );
    }

    // The server has no calendar of its own to answer on: the reply goes
    // as mail to the organiser, an iCalendar REPLY part beside a line of
    // text, which is how every calendar reads an answer from outside.
    final organizer = invite.organizer;
    if (organizer == null) {
      throw const SendFailed('The invitation names no organiser to reply to.');
    }
    final account = accountStore.read().firstWhere((a) => a.id == accountId);
    final me = MailAddress(email: account.emailAddress, name: account.senderName);
    await sendDraft(Draft(
      accountId: accountId,
      kind: ComposeKind.reply,
      to: [organizer],
      subject: inviteReplySubject(invite, response),
      // The name everyone else sees, as the calendar part has it; the
      // account's own label ("Personal") is for the folder list.
      htmlBody: '<p>${escapeHtml(account.senderName)} has '
          '${response.pastTense} this invitation.</p>'
          '${note.trim().isEmpty ? '' : '<p>${escapeHtml(note.trim())}</p>'}',
      calendarReply: iMipReply(invite, attendee: me, response: response),
      originalMessageId: messageId,
    ));
  }

  /// The accounts' calendars, held for the engine's life: where a calendar
  /// said it holds meetings online is remembered there.
  late final AccountCalendar _calendars = AccountCalendar(
    accessToken: oauthTokens.accessToken,
    accounts: accountStore.read,
  );

  @override
  Future<List<OnlineMeetingKind>> onlineMeetingsFor(String accountId) async {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    if (account == null) return const [];
    return _calendars.onlineMeetingsFor(account);
  }

  @override
  Future<CreatedMeeting> createMeeting(MeetingDraft meeting) async {
    final account = accountStore.read().firstWhere(
          (a) => a.id == meeting.accountId,
          orElse: () => throw StateError('Unknown account ${meeting.accountId}'),
        );
    // The account's calendar chooses the wire and asks for the token the
    // way that wire wants it; the engine's part is naming the account.
    // Invitations sent are mail in Sent Items.
    return _changing(
        account.id, () => _calendars.createMeeting(account, meeting));
  }

  @override
  Future<PreparedMeeting?> prepareOnlineMeeting(MeetingDraft meeting) async {
    final account = accountStore.read().firstWhere(
          (a) => a.id == meeting.accountId,
          orElse: () => throw StateError('Unknown account ${meeting.accountId}'),
        );
    return _calendars.prepareOnlineMeeting(account, meeting);
  }

  @override
  Future<bool> discardPreparedMeeting(PreparedMeeting prepared) async {
    final account = accountStore
        .read()
        .where((a) => a.id == prepared.accountId)
        .firstOrNull;
    // An account removed meanwhile took its calendar's access with it:
    // there is no trying again.
    if (account == null) return true;
    return _calendars.discardPreparedMeeting(account, prepared);
  }

  /// Not a shared mailbox's invitation, which is answered by mail.
  @override
  bool canProposeNewTime(String accountId) {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    return account != null &&
        account.provider == MailProvider.outlook &&
        !account.isShared;
  }

  /// Signed in with Microsoft or Google, so with a calendar the app
  /// reaches, and not a shared mailbox, answered by mail.
  @override
  bool canAnswerQuietly(String accountId) {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    return account != null && AccountCalendar.canRead(account);
  }

  @override
  Future<List<MailTip>> mailTips(String accountId, List<String> emails) async {
    if (emails.isEmpty) return const [];
    try {
      final t = await _transport(accountId);
      if (t is! GraphTransport) return const [];
      return await t.mailTips(emails);
    } catch (e) {
      debugPrint('[myemail] mail tips not read: $e');
      return const [];
    }
  }

  /// Each account's server settings, made when first asked for.
  final Map<String, ServerSettings> _serverSettings = {};

  @override
  ServerSettings? serverSettings(String accountId) {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    if (account == null ||
        account.authMethod != AuthMethod.oauth ||
        account.isShared) {
      return null;
    }
    // A token asked for the settings by name: a mailbox approved for mail
    // alone goes on reading its mail, and this says it needs consent.
    Future<String> token(List<String> scopes, bool force) =>
        oauthTokens.accessToken(accountId, force: force, scopes: scopes);
    Future<GraphTransport> graph() async {
      final t = await _transport(accountId);
      if (t is! GraphTransport) {
        throw const ConnectionFailed(
          'This account does not reach Microsoft Graph.',
        );
      }
      return t;
    }

    return _serverSettings[accountId] ??= switch (account.provider) {
      MailProvider.outlook => GraphServerSettings(
          api: GraphSettingsApi(
            accessToken: ({bool force = false}) =>
                token(MicrosoftOAuth.mailboxSettingsScopes, force),
          ),
          folderIdOf: (path) async => (await graph()).folderIdOf(path),
          pathsById: () async => (await graph()).folderPathsById(),
        ),
      MailProvider.gmail => GmailServerSettings(
          api: GmailSettingsApi(
            accessToken: ({bool force = false}) =>
                token(GoogleOAuth.gmailSettingsScopes, force),
          ),
          isArchive: (path) async =>
              _isAllMail(accountId, await _transport(accountId), path),
        ),
    };
  }

  @override
  Future<List<CalendarEvent>> calendarEvents(
    String accountId,
    DateTime start,
    DateTime end,
  ) async {
    // When it was asked, not answered: a read asked for after this one and
    // answered first is the newer, and this one must not undo it.
    final asked = DateTime.now();
    final account = _accountFor(accountId);
    final calendars = await _calendarsToRead(accountId);
    final found = <CalendarEvent>[];
    Object? mainFailure;
    await Future.wait([
      for (final calendar in calendars)
        _readCalendar(account, calendar, start, end, asked).then(
          (events) {
            found.addAll(events);
          },
          onError: (Object e) {
            mainFailure = e;
          },
        ),
    ]);
    final failure = mainFailure;
    if (failure != null) throw failure;
    found.sort(byStart);
    return found;
  }

  /// One of [account]'s calendars between [start] and [end], kept as read.
  /// One beside the main calendar that cannot be read gives what was kept
  /// of it; the main one's failure is the read's.
  Future<List<CalendarEvent>> _readCalendar(
    Account account,
    CalendarInfo calendar,
    DateTime start,
    DateTime end,
    DateTime asked,
  ) async {
    List<CalendarEvent> events;
    try {
      events = await _calendars.events(account, start, end, calendar: calendar);
    } catch (e) {
      if (calendar.isMain) rethrow;
      debugPrint('[myemail] calendar ${calendar.name} of '
          '${account.emailAddress} not read: $e');
      return (await cache.keptCalendar(account.id, start, end,
              calendarIds: {calendar.id}))
          .events;
    }
    // A read too long to look in the meetings' notes keeps the links to
    // join them that the reads of days found there (#39).
    if (!AccountCalendar.readsNotes(account, start, end)) {
      try {
        events = withLinksKept(
          events,
          (await cache.keptCalendar(account.id, start, end,
                  calendarIds: {calendar.id}))
              .events,
        );
      } catch (e) {
        debugPrint('[myemail] the links kept were not read: $e');
      }
    }
    try {
      await cache.keepCalendar(account.id, start, end, events,
          readAt: asked, calendarId: calendar.id);
    } catch (e) {
      // The calendar was read; only opening faster next time is lost.
      debugPrint('[myemail] could not keep the calendar read: $e');
    }
    return events;
  }

  @override
  Future<KeptCalendar> keptCalendarEvents(
    String accountId,
    DateTime start,
    DateTime end,
  ) async {
    final calendars = await keptCalendarsOf(accountId);
    return cache.keptCalendar(accountId, start, end, calendarIds: {
      CalendarEvent.mainCalendar,
      for (final c in calendars) c.id,
    });
  }

  /// How long an account's calendars are taken as last listed before the
  /// calendar lists them again: they change seldom, and each read asks for
  /// every one of them.
  static const calendarListFor = Duration(hours: 1);

  /// Each account's calendars as last listed here, and when.
  final Map<String, ({List<CalendarInfo> calendars, DateTime at})>
      _calendarLists = {};

  @override
  Future<List<CalendarInfo>> calendarsOf(String accountId) async {
    final calendars = await _calendars.calendars(_accountFor(accountId));
    _calendarLists[accountId] = (calendars: calendars, at: DateTime.now());
    try {
      await cache.keepCalendarList(accountId, calendars);
    } catch (e) {
      debugPrint('[myemail] could not keep the calendar list: $e');
    }
    return calendars;
  }

  @override
  Future<List<CalendarInfo>> keptCalendarsOf(String accountId) async {
    final listed = _calendarLists[accountId];
    if (listed != null) return listed.calendars;
    try {
      final kept = await cache.keptCalendarList(accountId);
      if (kept.isNotEmpty) return kept;
    } catch (e) {
      debugPrint('[myemail] could not read the kept calendar list: $e');
    }
    return [CalendarInfo.main(accountId)];
  }

  /// The calendars a read of [accountId]'s asks: as listed within
  /// [calendarListFor], or listed again. Where they cannot be listed
  /// (offline, or a Google sign-in from before the app asked), as kept,
  /// for the same while: the main one at least, as before there were more.
  Future<List<CalendarInfo>> _calendarsToRead(String accountId) async {
    final listed = _calendarLists[accountId];
    if (listed != null &&
        DateTime.now().difference(listed.at) < calendarListFor) {
      return listed.calendars;
    }
    try {
      return await calendarsOf(accountId);
    } catch (e) {
      debugPrint('[myemail] calendars of $accountId not listed: $e');
      final kept = await keptCalendarsOf(accountId);
      _calendarLists[accountId] = (calendars: kept, at: DateTime.now());
      return kept;
    }
  }

  @override
  Future<void> respondToEvent(
    CalendarEvent event,
    InviteResponse response, {
    String note = '',
    bool send = true,
    TimeSpan? proposal,
    bool wholeSeries = false,
  }) =>
      _changing(
        event.accountId,
        () => _calendars.respondToEvent(
          _accountFor(event.accountId),
          event,
          response,
          note: note,
          send: send,
          proposal: proposal,
          wholeSeries: wholeSeries,
        ),
      );

  @override
  Future<EventNotes> eventNotes(
    CalendarEvent event, {
    bool wholeSeries = false,
  }) =>
      _calendars.eventNotes(_accountFor(event.accountId), event,
          wholeSeries: wholeSeries);

  @override
  Future<void> updateEvent(
    CalendarEvent event,
    EventChange change, {
    bool wholeSeries = false,
  }) =>
      _changing(
          event.accountId,
          () => _calendars.updateEvent(
              _accountFor(event.accountId), event, change,
              wholeSeries: wholeSeries));

  @override
  Future<void> cancelEvent(
    CalendarEvent event, {
    String note = '',
    bool wholeSeries = false,
  }) =>
      _changing(
          event.accountId,
          () => _calendars.cancelEvent(_accountFor(event.accountId), event,
              note: note, wholeSeries: wholeSeries));

  @override
  Future<void> removeEvent(
    CalendarEvent event, {
    bool wholeSeries = false,
  }) =>
      _changing(
          event.accountId,
          () => _calendars.removeEvent(_accountFor(event.accountId), event,
              wholeSeries: wholeSeries));

  @override
  Future<void> forwardEvent(
    CalendarEvent event,
    List<MailAddress> to, {
    String note = '',
  }) =>
      _changing(
          event.accountId,
          () => _calendars.forwardEvent(_accountFor(event.accountId), event,
              to,
              note: note));

  // What a meeting's sheet asks (calendar ideas #44, #45): see
  // sheet_calendar.dart.

  @override
  Future<MeetingRepeat?> meetingRepeat(CalendarEvent event) =>
      _calendars.meetingRepeat(_accountFor(event.accountId), event);

  @override
  Future<void> changeOwnCopy(
    CalendarEvent event, {
    Reminder? reminder,
    EventShowAs? showAs,
    bool wholeSeries = false,
  }) =>
      _calendars.changeOwnCopy(_accountFor(event.accountId), event,
          reminder: reminder, showAs: showAs, wholeSeries: wholeSeries);

  @override
  Future<List<TimeSpan>> busyTimes(
    String accountId,
    DateTime start,
    DateTime end,
  ) =>
      _calendars.busyTimes(_accountFor(accountId), start, end);

  @override
  Future<Map<String, List<TimeSpan>?>> schedules(
    String accountId,
    List<String> emails,
    DateTime start,
    DateTime end,
  ) =>
      _calendars.schedules(_accountFor(accountId), emails, start, end);

  @override
  Future<CalendarMeeting?> meetingOnCalendar(
    String messageId,
    CalendarInvite invite,
  ) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final account = _accountFor(accountId);
    // Exchange links its meeting mail to the event, and for one meeting of
    // a series to that meeting: its own answer, asked first. Nothing else
    // links one, and a Gmail account is not connected to for nothing.
    String? linked;
    if (account.provider == MailProvider.outlook) {
      try {
        linked = await (await _transport(accountId)).linkedEventId(path, uid);
      } catch (_) {
        linked = null;
      }
    }
    return _calendars.meetingFor(account, invite, linkedEventId: linked);
  }

  @override
  Future<void> removeFromCalendar(CalendarMeeting meeting) =>
      _calendars.removeMeeting(_accountFor(meeting.accountId), meeting);

  @override
  Future<void> moveMeeting(CalendarMeeting meeting, CalendarInvite proposal) =>
      _calendars.moveMeeting(
        _accountFor(meeting.accountId),
        meeting,
        proposal,
      );

  /// The account by id, which the caller had from this engine.
  Account _accountFor(String accountId) => accountStore.read().firstWhere(
        (a) => a.id == accountId,
        orElse: () => throw StateError('Unknown account $accountId'),
      );

  @override
  Future<String> rawMessage(String messageId) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    return t.fetchRaw(path, uid);
  }

  @override
  Future<List<MailAttachment>> listAttachments(String messageId) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    return t.listAttachments(path, uid);
  }

  @override
  Future<OpenedHeaders> openedHeaders(String messageId) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    return OpenedHeaders.fromHeaders(
      await t.headerValues(path, uid, OpenedHeaders.headerNames),
    );
  }

  @override
  Future<Map<String, String>> messageHeaders(
    String messageId,
    List<String> names,
  ) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    return t.headerValues(path, uid, names);
  }

  @override
  bool answersReadReceipts(String accountId) =>
      accountStore.read().where((a) => a.id == accountId).firstOrNull?.provider ==
      MailProvider.gmail;

  @override
  Future<void> sendReadReceipt(String messageId) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final account = _accountFor(accountId);
    final t = await _transport(accountId);
    final asked = await t.headerValues(
      path,
      uid,
      const ['Disposition-Notification-To', 'Message-ID', 'Subject', 'Date', 'From', 'To'],
    );
    final request = OpenedHeaders.fromHeaders(asked);
    if (request.receiptTo == null) {
      throw const SendFailed('The message no longer asks for a read receipt.');
    }
    // To the one address the bar showed, never a list: enough_mail sends to
    // every address the header names, and the sender chose them all.
    final to = request.receiptAddress;
    if (to == null) {
      throw const SendFailed('It asks for one to go to several addresses.');
    }
    final original = em.MimeMessage();
    for (final MapEntry(:key, :value) in asked.entries) {
      original.addHeader(
        key,
        key == 'disposition-notification-to' ? '<$to>' : value,
      );
    }
    final receipt = em.MessageBuilder.buildReadReceipt(
      original,
      em.MailAddress(account.senderName, account.emailAddress),
      reportingUa: 'MyEmail',
      subject: 'Read: ${original.decodeSubject() ?? ''}'.trim(),
      textTemplate: readReceiptText,
    );
    await _send(account, await _credentialsFor(account), receipt);
    await _markReceiptAnswered(t, path, uid);
  }

  @override
  Future<void> declineReadReceipt(String messageId) async {
    try {
      final (folderId, uid) = splitMessageId(messageId);
      final (accountId, path) = splitFolderId(folderId);
      await _markReceiptAnswered(await _transport(accountId), path, uid);
    } catch (e) {
      debugPrint('[myemail] receipt request not marked answered: $e');
    }
  }

  Future<void> _markReceiptAnswered(ImapTransport t, String path, int uid) async {
    try {
      await t.markReceiptAnswered(path, uid);
    } catch (e) {
      debugPrint('[myemail] receipt request not marked answered: $e');
    }
  }

  @override
  Future<Uint8List> fetchAttachment(
    String messageId,
    String attachmentId,
  ) async {
    final (folderId, uid) = splitMessageId(messageId);
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    return t.fetchAttachment(path, uid, attachmentId);
  }

  @override
  Future<void> setRead(String messageId, bool isRead) =>
      setMessagesRead([messageId], isRead);

  @override
  Future<void> setFlagged(String messageId, bool isFlagged) =>
      setMessagesFlagged([messageId], isFlagged);

  @override
  Future<void> setMessagesRead(List<String> messageIds, bool isRead) =>
      _setFlagOn(messageIds, MessageFlag.seen, isRead);

  @override
  Future<void> setMessagesFlagged(List<String> messageIds, bool isFlagged) =>
      _setFlagOn(messageIds, MessageFlag.flagged, isFlagged);

  /// The flag with its day on a Microsoft account; the flag alone over
  /// IMAP, which keeps no day, and on which complete is the flag taken off.
  @override
  Future<void> setFollowUp(
    List<String> messageIds, {
    DateTime? due,
    bool complete = false,
  }) =>
      _followUp(messageIds, due: due, complete: complete, keep: true);

  /// [setFollowUp]; see [_setFlagOn] for [keep].
  Future<void> _followUp(
    List<String> messageIds, {
    DateTime? due,
    bool complete = false,
    required bool keep,
  }) =>
      _setFlagOn(
        messageIds,
        MessageFlag.flagged,
        !complete,
        keep: keep,
        kind: PendingKind.followUp,
        due: due,
        store: (t, path, uids) => t is GraphTransport
            ? t.storeFollowUp(path, uids: uids, due: due, complete: complete)
            : t.storeFlag(path,
                uids: uids, flag: MessageFlag.flagged, set: !complete),
      );

  @override
  Future<List<MessageMove>> moveMessages(
    List<String> messageIds,
    String toFolderId,
  ) =>
      _moveMessages(messageIds, toFolderId, keep: true);

  /// [moveMessages]. With [keep], what the server cannot be reached for is
  /// kept for later rather than failing: see [_moveOrKeep]. A move into
  /// another account never is, needing both servers at once.
  Future<List<MessageMove>> _moveMessages(
    List<String> messageIds,
    String toFolderId, {
    required bool keep,
  }) async {
    if (messageIds.isEmpty) return const [];
    final (toAccount, toPath) = splitFolderId(toFolderId);
    final moves = <MessageMove>[];
    final went = <String>[];
    for (final group in _groupByFolder(messageIds).entries) {
      final (accountId, fromPath) = splitFolderId(group.key);
      if (accountId != toAccount) {
        await _moveAcross(group.key, group.value, toFolderId,
            done: moves, went: went);
        continue;
      }
      if (fromPath == toPath) continue;
      await _moveOrKeep(
        PendingKind.move,
        accountId,
        fromPath,
        group.value,
        toPath,
        keep: keep,
        done: moves,
        went: went,
      );
    }
    return moves;
  }

  /// One folder's part of a move, or of a delete into Trash, within one
  /// account. Adds what went to [done], and the ids it went from to [went].
  ///
  /// With [keep], what the server cannot be reached for is kept for later
  /// instead ([serverOutOfReach]; see [KeepsChangesForLater]): all of it,
  /// or the part that had not gone, which [done] and [went] then hold as
  /// waiting. So is all of it, unsent, where changes for the account are
  /// waiting already, to reach the server after them.
  ///
  /// Otherwise a failure is thrown as it is when nothing in the batch has
  /// gone ([done] empty), and as a [PartialMove] naming what has.
  Future<void> _moveOrKeep(
    PendingKind kind,
    String accountId,
    String fromPath,
    List<int> uids,
    String toPath, {
    required bool keep,
    required List<MessageMove> done,
    required List<String> went,
  }) async {
    final folderId = MailFolder.idFor(accountId, fromPath);
    final toFolderId = MailFolder.idFor(accountId, toPath);
    Future<void> keepThem(List<int> some) async {
      done.add(
          await _keepMoves(kind, accountId, fromPath, some, toPath: toPath));
      went.addAll(_idsIn(folderId, some));
    }

    if (keep && await _isWaiting(accountId)) return keepThem(uids);
    _Moved result;
    try {
      result = await _moveGroup(accountId, fromPath, uids, toPath);
    } catch (e) {
      if (keep && serverOutOfReach(e)) return keepThem(uids);
      if (done.isEmpty) rethrow;
      throw PartialMove(done: done, moved: went, cause: e);
    }
    final (:landed, :moved, :stopped) = result;
    done.add(MessageMove(
      fromFolderId: folderId,
      toFolderId: toFolderId,
      movedIds: [
        for (final uid in landed ?? const <int>[])
          MailMessage.idFor(toFolderId, uid),
      ],
      messageIds: moved.headers,
    ));
    went.addAll(_idsIn(folderId, moved.uids));
    if (stopped == null) return;
    final gone = moved.uids.toSet();
    final left = [
      for (final uid in uids)
        if (!gone.contains(uid)) uid,
    ];
    if (keep && serverOutOfReach(stopped) && left.isNotEmpty) {
      return keepThem(left);
    }
    throw PartialMove(done: done, moved: went, cause: stopped);
  }

  static List<String> _idsIn(String folderId, Iterable<int> uids) =>
      [for (final uid in uids) MailMessage.idFor(folderId, uid)];

  /// One folder's part of a move into another account, which no server
  /// does: each message is copied across as it is, read or not, flagged or
  /// not, and dated when it arrived, and then the ones that made it are
  /// deleted here the way any delete is, into this account's Trash.
  ///
  /// Copies first, so a failure part way leaves a message in both places
  /// and never in neither. The ones copied before a failure are still
  /// deleted here and reported, as a [PartialMove], with the failure; so is
  /// a delete here that would not go, since the copies are there by then.
  Future<void> _moveAcross(
    String fromFolderId,
    List<int> uids,
    String toFolderId, {
    required List<MessageMove> done,
    required List<String> went,
  }) async {
    final (fromAccount, fromPath) = splitFolderId(fromFolderId);
    final (toAccount, toPath) = splitFolderId(toFolderId);
    final from = await _transport(fromAccount);
    final to = await _transport(toAccount);

    // Each original's copy there, by the original's uid; null where the
    // server did not say what it called it. And each one's Message-ID, read
    // now, because the delete is about to make the cache forget it.
    final copies = <int, String?>{};
    final headers = <int, String>{};
    Object? stopped;
    for (final uid in uids) {
      try {
        final cached = await cache.readMessage(fromAccount, fromPath, uid);
        final copy = await to.fileMessage(
          toPath,
          await from.fetchRaw(fromPath, uid),
          seen: cached?.isRead ?? true,
          flagged: cached?.isFlagged ?? false,
          arrived: cached?.arrived ?? cached?.date,
        );
        copies[uid] = copy == null ? null : MailMessage.idFor(toFolderId, copy);
        if (cached?.messageId case final id? when id.isNotEmpty) {
          headers[uid] = id;
        }
      } catch (e) {
        stopped = e;
        break;
      }
    }
    if (copies.isEmpty) {
      if (done.isEmpty) throw stopped!;
      throw PartialMove(done: done, moved: went, cause: stopped!);
    }
    _syncBehind(toAccount, to, toPath);

    final originals = [
      for (final uid in copies.keys) MailMessage.idFor(fromFolderId, uid),
    ];
    MessageMove? binned;
    List<String> removed;
    try {
      binned = (await _deleteMessages(originals, keep: true)).firstOrNull;
      removed = originals;
    } catch (e) {
      binned = e is PartialMove ? e.done.firstOrNull : null;
      removed = e is PartialMove ? e.moved : const [];
      final kept = originals.length - removed.length;
      stopped = ConnectionFailed(
        '${kept == 1 ? 'One message was' : '$kept messages were'} copied to '
        'the other account but could not be taken out of this one, so '
        '${kept == 1 ? 'it is' : 'they are'} in both. '
        '(${e is ReadableError ? e.message : e})',
      );
    }
    if (removed.isNotEmpty) {
      final gone = [for (final id in removed) splitMessageId(id).$2];
      final landed = [for (final uid in gone) copies[uid]];
      done.add(MessageMove(
        fromFolderId: fromFolderId,
        toFolderId: toFolderId,
        movedIds: landed.contains(null) ? const [] : landed.cast<String>(),
        messageIds: [for (final uid in gone) ?headers[uid]],
        originals: binned,
      ));
      went.addAll(removed);
    }
    if (stopped != null) {
      if (done.isEmpty) throw stopped;
      throw PartialMove(done: done, moved: went, cause: stopped);
    }
  }

  /// One folder's part of a batch move, into [toPath] in the same account.
  ///
  /// A failure before anything went is thrown as it is; one part way
  /// through comes back as [stopped], with what did go. See [_moveOrKeep],
  /// which says what either means for the batch.
  Future<_Moved> _moveGroup(
    String accountId,
    String fromPath,
    List<int> uids,
    String toPath,
  ) async {
    final t = await _transport(accountId);
    await _beforeMovingOut(accountId, t, fromPath);
    // Out of Gmail's All Mail only ever by a copy: see _isAllMail.
    final copyOnly = await _isAllMail(accountId, t, fromPath);
    List<int>? landed;
    var moved = uids;
    Object? stopped;
    try {
      landed = copyOnly
          ? await t.copyMessages(fromPath, uids, toPath)
          : await t.moveMessages(fromPath, uids, toPath);
    } on MovedInPart catch (part) {
      landed = part.landed;
      moved = part.moved;
      stopped = part.cause;
    }
    // Read before the cache forgets them, which is the last place they
    // can be read from here.
    final headers = await cache.messageIdsFor(accountId, fromPath, moved);
    // A copy out of All Mail leaves the message in it, as it should be.
    if (!copyOnly) {
      await cache.deleteUids(accountId, fromPath, moved.toSet());
      _handled(_uidsIn('$accountId:$fromPath', moved));
    }
    // The destination picks the new messages up on its next sync; it may
    // not be cached at all yet, and guessing UIDs would be worse. That sync
    // is begun now, behind the move, and not waited for: see [_syncBehind].
    //
    // Best-effort. The move has happened by now, and on a weak connection
    // this is what failed: the app then said the message was where it was
    // and put its row back, although it was already in Trash.
    _syncBehind(accountId, t, toPath);
    return (
      landed: landed,
      moved: (uids: moved, headers: headers),
      stopped: stopped,
    );
  }

  @override
  Future<List<MessageMove>> deleteMessages(List<String> messageIds) =>
      _deleteMessages(messageIds, keep: true);

  /// [deleteMessages]; see [_moveMessages] for [keep].
  Future<List<MessageMove>> _deleteMessages(
    List<String> messageIds, {
    required bool keep,
  }) async {
    if (messageIds.isEmpty) return const [];
    final moves = <MessageMove>[];
    final went = <String>[];
    for (final group in _groupByFolder(messageIds).entries) {
      final (accountId, fromPath) = splitFolderId(group.key);
      final t = await _transport(accountId);
      final trash = await _trashPath(accountId, t);
      if (trash == null || fromPath == trash) {
        // Already in Trash, or the account has none: delete for good. There
        // is nothing to put back, and the empty entry is how the caller
        // knows not to offer.
        await _deleteForGood(accountId, fromPath, group.value,
            keep: keep, done: moves, went: went);
        continue;
      }
      await _moveOrKeep(
        PendingKind.delete,
        accountId,
        fromPath,
        group.value,
        trash,
        keep: keep,
        done: moves,
        went: went,
      );
    }
    return moves;
  }

  /// One folder's part of a delete for good, for a folder with nowhere to
  /// put its mail: as [_moveOrKeep] in all else.
  Future<void> _deleteForGood(
    String accountId,
    String path,
    List<int> uids, {
    required bool keep,
    required List<MessageMove> done,
    required List<String> went,
  }) async {
    final folderId = MailFolder.idFor(accountId, path);
    Future<void> keepThem(List<int> some) async {
      done.add(await _keepMoves(PendingKind.delete, accountId, path, some,
          toPath: path));
      went.addAll(_idsIn(folderId, some));
    }

    if (keep && await _isWaiting(accountId)) return keepThem(uids);
    // On every server: a delete for good marks no number gone, on Graph
    // either. See [_beforeMovingOut].
    await _landed(folderId);
    var stored = uids;
    Object? stopped;
    try {
      final t = await _transport(accountId);
      await t.storeFlag(path, uids: uids, flag: MessageFlag.deleted, set: true);
      await t.expunge(path);
    } on FlaggedInPart catch (part) {
      // Microsoft deletes one message at a time, and some went: those are
      // gone here too, and only the rest come back on screen, or wait.
      stored = part.stored;
      stopped = part.cause;
    } catch (e) {
      if (keep && serverOutOfReach(e)) return keepThem(uids);
      if (done.isEmpty) rethrow;
      throw PartialMove(done: done, moved: went, cause: e);
    }
    await cache.deleteUids(accountId, path, stored.toSet());
    _handled(_uidsIn(folderId, stored));
    done.add(MessageMove(
      fromFolderId: folderId,
      toFolderId: folderId,
      movedIds: const [],
    ));
    went.addAll(_idsIn(folderId, stored));
    if (stopped == null) return;
    final gone = stored.toSet();
    final left = [
      for (final uid in uids)
        if (!gone.contains(uid)) uid,
    ];
    if (keep && serverOutOfReach(stopped) && left.isNotEmpty) {
      return keepThem(left);
    }
    throw PartialMove(done: done, moved: went, cause: stopped);
  }

  @override
  Future<void> undoMoves(List<MessageMove> moves) async {
    for (final move in moves) {
      if (move.isWaiting) {
        await _takeBack(move);
        continue;
      }
      // The move back waits for the sync behind the move, over IMAP only:
      // see [_beforeMovingOut]. On Graph that wait was the rest of a scan
      // back through Deleted Items, with nothing on screen.
      var ids = move.movedIds;
      if (ids.isEmpty) ids = await _locate(move.toFolderId, move.messageIds);
      if (ids.isEmpty) {
        throw const ConnectionFailed(
          'Those messages could not be found to put back.',
        );
      }
      final originals = move.originals;
      if (originals == null) {
        // Not kept for later where the server is out of reach: the message
        // would stay out of sight until it went, and Undo is for now.
        await _moveMessages(ids, move.fromFolderId, keep: false);
        // And the one behind the move back: the lists, asked again once
        // this is done, draw what the device has first.
        await _landed(move.fromFolderId);
        continue;
      }
      // From another account: the originals come back out of Trash, and
      // only then do the copies go, so a failure leaves a message in both
      // accounts and never in neither.
      await undoMoves([originals]);
      await _takeOut(ids);
    }
  }

  /// Take the copies a move into another account made back out of the
  /// folder they went to, where they are, without Trash.
  ///
  /// Not into Trash and out again, which deletes a message everywhere.
  /// Gmail keeps one message per Message-ID, so a copy filed into a Gmail
  /// account that had the message already is that message, with the
  /// folder's label added, and this way only the label goes. A copy Gmail
  /// did not have before stays in All Mail; on Microsoft's servers, which
  /// make a new message every time, it is deleted.
  Future<void> _takeOut(List<String> messageIds) async {
    for (final group in _groupByFolder(messageIds).entries) {
      final (accountId, path) = splitFolderId(group.key);
      final t = await _transport(accountId);
      // The sync behind the copy's arrival done first: see
      // [_beforeMovingOut].
      await _landed(group.key);
      await t.storeFlag(path,
          uids: group.value, flag: MessageFlag.deleted, set: true);
      await t.expunge(path);
      await cache.deleteUids(accountId, path, group.value.toSet());
      _handled(_uidsIn(group.key, group.value));
    }
  }

  /// Find messages in [folderId] by the `Message-ID` they carry.
  ///
  /// The folder is synced first: this is the path taken when the server
  /// moved the mail without saying where, so the destination may never have
  /// been opened and have nothing cached at all.
  ///
  /// Not found in the cache is not always not in the folder. On Microsoft
  /// a sync looks back only as far as the rows cached, and mail moved in
  /// keeps the date it came with, so one older than all of them was taken
  /// for gone: last week's message snoozed after this morning's never came
  /// back. What the cache lacks is asked for by its Message-ID there.
  Future<List<String>> _locate(
    String folderId,
    List<String> messageIds,
  ) async {
    if (messageIds.isEmpty) return const [];
    final (accountId, path) = splitFolderId(folderId);
    final t = await _transport(accountId);
    // One behind a move into it first, so the two do not run side by side
    // and the mail found here is not then written back by that one after
    // it is moved out. See [_syncBehind].
    await _landed(folderId);
    await _sync(accountId, t).sync(path);
    final wanted = messageIds.toSet();
    final uids = [
      ...await cache.uidsForMessageIds(accountId, path, wanted),
    ];
    if (t is GraphTransport) {
      final rest = wanted.difference(
        (await cache.messageIdsFor(accountId, path, uids)).toSet(),
      );
      if (rest.isNotEmpty) {
        for (final h in await t.headersWithMessageIds(path, rest)) {
          if (!uids.contains(h.uid)) uids.add(h.uid);
        }
      }
    }
    return [for (final uid in uids) MailMessage.idFor(folderId, uid)];
  }

  @override
  Future<List<MailMessage>> searchMessages(
    String query,
    SearchScope scope, {
    int limit = 100,
    SearchField field = SearchField.all,
  }) async {
    if (query.trim().isEmpty) return const [];
    final wide = scope.folderId == null;
    final failures = <(Object, StackTrace)>[];
    final targets = await _searchTargets(scope, failures);

    // Across accounts, one that fails (no signal, a sign-in to renew, a
    // folder deleted elsewhere) leaves the others' results standing. It
    // used to throw them all away. Only when nothing at all could be
    // searched is it an error, a lost connection as much as any: an empty
    // list then said "No messages found" of mail never looked for. A
    // failed folder is null here, which an empty one is not.
    final List<List<MailMessage>?> results;
    if (wide) {
      final byAccount = <String, List<int>>{};
      for (final (i, t) in targets.indexed) {
        (byAccount[t.accountId] ??= []).add(i);
      }
      final found = List<List<MailMessage>?>.filled(targets.length, null);
      await Future.wait([
        for (final MapEntry(key: accountId, value: at) in byAccount.entries)
          _searchAccount(
            accountId,
            [for (final i in at) targets[i]],
            query,
            limit,
            field,
            failures,
          ).then((answers) {
            for (final (j, i) in at.indexed) {
              found[i] = answers[j];
            }
          }),
      ]);
      results = found;
    } else {
      results = await Future.wait([
        for (final t in targets) _searchOneFolder(t, query, limit, field),
      ]);
    }
    if (failures.isNotEmpty && results.every((r) => r == null)) {
      final (error, stack) = failures.first;
      Error.throwWithStackTrace(error, stack);
    }

    // On Gmail a label is the same message seen from another folder, so
    // one message could come back once from the Inbox and again from each
    // label on it, filling the list with copies. One per Message-ID per
    // account: the Inbox's copy where there is one, then a label's, and
    // All Mail's last. All Mail is asked only for mail no other folder has
    // (see _searchTargets), and should Gmail hand back a copy anyway, a
    // move made from it would leave the message in the Inbox or under its
    // label as well.
    int rank(FolderRole role) => switch (role) {
          FolderRole.inbox => 0,
          FolderRole.archive => 2,
          _ => 1,
        };
    final seen = <String>{};
    final unique = <MailMessage>[];
    for (final tier in [0, 1, 2]) {
      for (final (i, found) in results.indexed) {
        if (rank(targets[i].role) != tier) continue;
        for (final m in found ?? const <MailMessage>[]) {
          final id = m.messageId;
          if (id != null && !seen.add('${m.accountId}\u0000$id')) continue;
          unique.add(m);
        }
      }
    }
    unique.sort((a, b) => b.date.compareTo(a.date));
    return unique.take(limit).toList();
  }

  @override
  bool canRecoverDeleted(String accountId) {
    final account =
        accountStore.read().where((a) => a.id == accountId).firstOrNull;
    return account != null &&
        account.provider == MailProvider.outlook &&
        account.authMethod == AuthMethod.oauth;
  }

  @override
  Future<List<RecoverableMessage>> recoverableMessages(
    String accountId, {
    String query = '',
    int offset = 0,
    int limit = 50,
  }) async {
    final t = await _transport(accountId);
    if (t is! GraphTransport) {
      throw FolderOperationNotSupported(accountId, 'recover deleted items');
    }
    return t.recoverable(skip: offset, top: limit, query: query);
  }

  @override
  Future<int> recoverMessages(String accountId, List<String> ids) async {
    final t = await _transport(accountId);
    if (t is! GraphTransport) {
      throw FolderOperationNotSupported(accountId, 'recover deleted items');
    }
    // The Inbox's next sync finds what came back, and numbers it.
    return t.recover(ids);
  }

  /// The folder snoozed mail waits in, at the top of each account.
  static const snoozedFolderName = 'Snoozed';

  @override
  Future<List<MessageMove>> snooze(
    List<String> messageIds,
    DateTime until,
  ) async {
    final moves = <MessageMove>[];
    for (final group in _groupByFolder(messageIds).entries) {
      final (accountId, fromPath) = splitFolderId(group.key);
      if (fromPath == snoozedFolderName) continue;
      final t = await _transport(accountId);
      final remote = folderLists.read(accountId) ?? await t.listFolders();
      if (!remote.any((f) => f.path == snoozedFolderName)) {
        await t.createFolder(snoozedFolderName);
        await loadFolders(accountId);
      }
      final entries = <SnoozedEntry>[];
      final ids = <String>[];
      for (final uid in group.value) {
        final header =
            (await cache.readMessage(accountId, fromPath, uid))?.messageId;
        if (header == null || header.isEmpty) continue;
        entries.add((
          accountId: accountId,
          messageId: header,
          fromPath: fromPath,
          snoozedPath: snoozedFolderName,
          until: until,
        ));
        ids.add(MailMessage.idFor(group.key, uid));
      }
      if (ids.isEmpty) continue;
      // Written down before the move: a move that went through with nothing
      // to say when it comes back would leave it waiting for ever.
      await cache.addSnoozed(entries);
      moves.addAll(await moveMessages(
        ids,
        MailFolder.idFor(accountId, snoozedFolderName),
      ));
    }
    return moves;
  }

  @override
  Future<int> wakeSnoozed({DateTime? now}) async =>
      (await _wakeSnoozed(now: now)).woken;

  @override
  Future<List<String>> wakeSnoozedMail({DateTime? now}) async =>
      (await _wakeSnoozed(now: now)).back;

  /// [wakeSnoozed]: how many came back, and the ids of those found again
  /// where they came back to.
  Future<({int woken, List<String> back})> _wakeSnoozed({
    DateTime? now,
  }) async {
    final at = now ?? DateTime.now();
    List<SnoozedEntry> due;
    try {
      due = [
        for (final e in await cache.readSnoozed())
          if (!e.until.isAfter(at)) e,
      ];
    } catch (e) {
      debugPrint('[myemail] could not read snoozed mail: $e');
      return (woken: 0, back: const <String>[]);
    }
    // No accounts at all is the stored settings not read at this moment,
    // not every account removed: each snooze due would be let go below as
    // one whose account is gone, and its message left in Snoozed for good.
    if (due.isNotEmpty && accountStore.read().isEmpty) {
      return (woken: 0, back: const <String>[]);
    }
    // A snooze whose move has not reached the server yet. Not found in
    // Snoozed, it was let go as taken out by hand, and the move, when it
    // went, left the message there for good.
    Set<(String, String)> moving;
    try {
      moving = {
        for (final c in await cache.readPending())
          if (c.messageId case final id?) (c.accountId, id),
      };
    } catch (_) {
      moving = const {};
    }
    var woken = 0;
    final brought = <String>[];
    for (final e in due) {
      if (moving.contains((e.accountId, e.messageId))) continue;
      try {
        if (accountStore.read().every((a) => a.id != e.accountId)) {
          await cache.removeSnoozed(e.accountId, e.messageId);
          continue;
        }
        final waiting = MailFolder.idFor(e.accountId, e.snoozedPath);
        final ids = await _locate(waiting, [e.messageId]);
        if (ids.isEmpty) {
          // Taken out of Snoozed by hand: nothing to bring back.
          await cache.removeSnoozed(e.accountId, e.messageId);
          continue;
        }
        final t = await _transport(e.accountId);
        final remote = folderLists.read(e.accountId) ?? await t.listFolders();
        final back = remote.any((f) => f.path == e.fromPath)
            ? e.fromPath
            : remote
                    .where((f) => f.role == FolderRole.inbox)
                    .firstOrNull
                    ?.path ??
                'INBOX';
        final target = MailFolder.idFor(e.accountId, back);
        // Tried again next time where the server is out of reach, rather
        // than kept: the snooze stays written down until it is back.
        final moves = await _moveMessages(ids, target, keep: false);
        // Its row where it landed, before it is marked unread there: the
        // background announces it from that row. See [_syncBehind].
        await _landed(target);
        var landed = [for (final m in moves) ...m.movedIds];
        if (landed.isEmpty) landed = await _locate(target, [e.messageId]);
        if (landed.isNotEmpty) {
          await _setFlagOn(landed, MessageFlag.seen, false, keep: false);
        }
        await cache.removeSnoozed(e.accountId, e.messageId);
        woken++;
        brought.addAll(landed);
      } catch (error) {
        debugPrint('[myemail] snoozed mail not back yet: $error');
      }
    }
    return (woken: woken, back: brought);
  }

  @override
  Future<DateTime?> nextSnoozeWake() async {
    final all = await cache.readSnoozed();
    if (all.isEmpty) return null;
    return all.map((e) => e.until).reduce((a, b) => a.isBefore(b) ? a : b);
  }

  @override
  Future<List<MailMessage>> flaggedMessages(
    String accountId, {
    int limit = 100,
  }) async {
    final account = _accountFor(accountId);
    final t = await _transport(accountId);
    final remote = folderLists.read(accountId) ?? await t.listFolders();
    final leftOut = {
      for (final f in remote)
        if (f.role == FolderRole.deleted || f.role == FolderRole.junk) f.path,
    };
    final List<MailMessage> rows;
    if (t is GraphTransport) {
      final found = [
        for (final h in await t.flaggedHits(limit: limit))
          if (!leftOut.contains(h.path)) h,
      ];
      rows = <MailMessage>[];
      for (final path in {for (final h in found) h.path}) {
        final mine = [
          for (final h in found)
            if (h.path == path) h,
        ];
        final due = {for (final h in mine) h.hit.uid: h.due};
        for (final m in await _rowsFor(
            accountId, path, t, [for (final h in mine) h.hit])) {
          rows.add(m.copyWith(flagDue: due[m.uid]));
        }
      }
    } else {
      // Gmail: All Mail holds every label's mail, so the flag is asked of it
      // once. A star is the message's, whichever label it is seen under.
      final all = remote.where((f) => f.role == FolderRole.archive).firstOrNull;
      final path = all?.path ?? 'INBOX';
      final hits = await t.filterHits(
        path,
        MessageFilter.flagged,
        ownAddress: account.emailAddress,
        limit: limit,
      );
      rows = await _flaggedRowsFor(accountId, path, t, hits);
    }
    // Flagged here while the server was out of reach, which it does not
    // know of yet; and not what is on its way to Trash, which a Gmail
    // message in All Mail is from its Inbox.
    final waiting = await _overlay(accountId);
    rows.removeWhere((m) => waiting.deletes(m.messageId));
    final shown = {for (final m in rows) m.messageId ?? m.id};
    for (final (:path, :message)
        in await _flaggedHere(accountId, waiting: waiting)) {
      if (leftOut.contains(path)) continue;
      final row = message.toMailMessage(
        accountId: accountId,
        folderId: MailFolder.idFor(accountId, path),
      );
      if (shown.add(row.messageId ?? row.id)) rows.add(row);
    }
    return rows
      ..removeWhere((m) => !m.isFlagged)
      ..sort((a, b) => b.date.compareTo(a.date));
  }

  /// Gmail's rows for the starred [hits] in All Mail, at [path]. A star's
  /// headers are fetched once, the first time Flagged shows it, and kept
  /// for as long as the app runs; after that only its flags are asked, the
  /// rest of a message never changing. All Mail is seldom synced, so its
  /// rows are seldom cached, and every star's headers were fetched again
  /// on every refresh, a minute apart while Flagged was open, and dropped:
  /// up to 500 at a time, about a megabyte, on the account's one
  /// connection. Now a refresh is the search, and one request for the
  /// flags of the stars already seen.
  Future<List<MailMessage>> _flaggedRowsFor(
    String accountId,
    String path,
    ImapTransport t,
    List<SearchHit> hits,
  ) async {
    final key = MailFolder.idFor(accountId, path);
    final seen = _flaggedSeen[key] ?? const <int, MailMessage>{};
    final known = [
      for (final h in hits)
        if (seen.containsKey(h.uid)) h.uid,
    ];
    final fresh = await _rowsFor(accountId, path, t, [
      for (final h in hits)
        if (!seen.containsKey(h.uid)) h,
    ]);
    final flags = {
      for (final f in await t.fetchFlagsByUids(path, known)) f.uid: f,
    };
    final waiting = await _overlay(accountId);
    final rows = [
      ...fresh,
      for (final uid in known)
        if ((seen[uid], flags[uid]) case (final m?, final f?)
            when !waiting.hides(path, uid, m.messageId))
          _rowLaidOver(
            waiting,
            path,
            m.copyWith(
              isRead: f.isRead,
              isFlagged: f.isFlagged,
              isAnswered: f.isAnswered,
              isForwarded: f.isForwarded,
            ),
          ),
    ];
    _flaggedSeen[key] = {for (final m in rows) m.uid: m};
    return rows;
  }

  /// The rows [_flaggedRowsFor] last answered with, by All Mail's path and
  /// uid: what its next answer needs no headers for.
  final _flaggedSeen = <String, Map<int, MailMessage>>{};

  @override
  Future<List<MailMessage>> cachedFlagged(
    String accountId, {
    int limit = 100,
  }) async {
    final remote = folderLists.read(accountId) ?? const <RemoteFolder>[];
    final roles = {for (final f in remote) f.path: f.role};
    final waiting = await _overlay(accountId);
    final found = [
      for (final f in await cache.readFlagged(accountId, limit: limit * 2))
        if (!waiting.hides(f.path, f.message.uid, f.message.messageId) &&
            !waiting.deletes(f.message.messageId))
          (path: f.path, message: _laidOver(waiting, f.path, f.message)),
      // Flagged here while the server was out of reach.
      ...await _flaggedHere(accountId, waiting: waiting),
    ];
    final seen = <String>{};
    final rows = <MailMessage>[];
    // All Mail's copy first where a Gmail message is in more than one
    // folder, as the server's answer will have it.
    final ordered = [
      for (final f in found)
        if (roles[f.path] == FolderRole.archive) f,
      for (final f in found)
        if (roles[f.path] != FolderRole.archive) f,
    ];
    for (final (:path, :message) in ordered) {
      final role = roles[path];
      if (role == FolderRole.deleted || role == FolderRole.junk) continue;
      if (!message.isFlagged) continue;
      final key = message.messageId ?? '$path#${message.uid}';
      if (!seen.add(key)) continue;
      final folderId = MailFolder.idFor(accountId, path);
      rows.add(message.toMailMessage(accountId: accountId, folderId: folderId));
    }
    rows.sort((a, b) => b.date.compareTo(a.date));
    return rows.take(limit).toList();
  }

  @override
  Future<List<MailMessage>> filterMessages(
    String folderId,
    MessageFilter filter, {
    int limit = 100,
  }) async {
    if (filter == MessageFilter.all) return const [];
    final (accountId, path) = splitFolderId(folderId);
    final account = _accountFor(accountId);
    final t = await _transport(accountId);
    final hits = await t.filterHits(
      path,
      filter,
      ownAddress: account.emailAddress,
      limit: limit,
    );
    return _rowsFor(accountId, path, t, hits);
  }

  /// One account's part of a search of more than one folder: each of
  /// [targets], its folders, answered in the same order, null where its
  /// search failed and the failure in [failures].
  ///
  /// A Microsoft mailbox is searched whole, a page at a time, and the hits
  /// sorted into the folders asked about; those in any other folder, Junk
  /// and Deleted Items, are left out. One search a folder was forty
  /// requests for forty folders, three at a time, and every search for
  /// half-typed words, and every move made from the results, ran them all
  /// again. Gmail's labels are asked one by one: see [_searchTargets].
  Future<List<List<MailMessage>?>> _searchAccount(
    String accountId,
    List<_SearchTarget> targets,
    String query,
    int limit,
    SearchField field,
    List<(Object, StackTrace)> failures,
  ) async {
    List<MailMessage>? failed(Object e, StackTrace s) {
      failures.add((e, s));
      return null;
    }

    try {
      final t = await _transport(accountId);
      if (t is GraphTransport) {
        final hits = await t.searchHitsEverywhere(
          query,
          paths: {for (final target in targets) target.path},
          limit: limit,
          field: field,
        );
        return [
          for (final target in targets)
            await _rowsFor(accountId, target.path, t, [
              for (final h in hits)
                if (h.path == target.path) h.hit,
            ]),
        ];
      }
    } catch (e, s) {
      failed(e, s);
      return List.filled(targets.length, null);
    }
    return Future.wait([
      for (final target in targets)
        _searchOneFolder(target, query, limit, field)
            .then<List<MailMessage>?>((found) => found, onError: failed),
    ]);
  }

  Future<List<MailMessage>> _searchOneFolder(
    _SearchTarget target,
    String query,
    int limit,
    SearchField field,
  ) async {
    final (:accountId, :path, role: _, :unlabelledOnly) = target;
    final t = await _transport(accountId);
    final hits = await t.searchHits(
      path,
      query,
      limit: limit,
      field: field,
      unlabelledOnly: unlabelledOnly,
    );
    return _rowsFor(accountId, path, t, hits);
  }

  /// [hits] in one folder as rows, newest first as they came: from the
  /// header the server sent with each where it sent one, else from the
  /// cache, and the rest fetched in one request.
  Future<List<MailMessage>> _rowsFor(
    String accountId,
    String path,
    ImapTransport t,
    List<SearchHit> hits,
  ) async {
    // Growable, as the answer with hits is: [flaggedMessages] adds to and
    // takes from it, and a const list throws on either.
    if (hits.isEmpty) return <MailMessage>[];
    final folderId = MailFolder.idFor(accountId, path);

    MailMessage row(
      RemoteHeader h, {
      String? preview,
      List<String>? names,
      Importance? importance,
    }) =>
        MailMessage(
          id: MailMessage.idFor(folderId, h.uid),
          accountId: accountId,
          folderId: folderId,
          uid: h.uid,
          subject: h.subject,
          from: h.from,
          to: h.to,
          cc: h.cc,
          replyTo: h.replyTo,
          date: h.date,
          arrived: h.arrived,
          preview: preview ?? h.preview,
          isRead: h.isRead,
          isFlagged: h.isFlagged,
          isAnswered: h.isAnswered,
          isForwarded: h.isForwarded,
          hasAttachments: h.hasAttachments,
          // A Microsoft hit says only that it has files; the cached row may
          // know what they are called.
          attachmentNames: h.attachmentNames ?? names ?? const [],
          importance: h.importance ?? importance ?? Importance.normal,
          sizeBytes: h.sizeBytes,
          isMeeting: h.isMeeting,
          messageId: h.messageId,
          inReplyTo: h.inReplyTo,
          conversationId: h.conversationId,
        );

    // Anything already cached is read in one go and brings its preview
    // along. What the search brought a header for needs nothing more, and
    // only the rest is fetched, all of it in one request.
    final cached = {
      for (final c in await cache.readHeaders(
        accountId,
        path,
        [for (final hit in hits) hit.uid],
      ))
        c.uid: c,
    };
    final rows = <MailMessage>[];
    final missing = <int>[];
    final caughtUp = <int, CachedFlags>{};
    for (final hit in hits) {
      final c = cached[hit.uid];
      if (hit.header case final h?) {
        // The server's word, just given, over the cached row's: a Microsoft
        // sync keeps only the newest rows' flags current, so an older one
        // read in Outlook still showed bold here. The cached row is brought
        // up to date with it, so a move or an open from the results agrees.
        rows.add(row(
          h,
          preview: c != null && h.preview.isEmpty ? c.preview : null,
          names: c?.attachmentNames,
          importance: c?.importance,
        ));
        if (c != null &&
            (c.isRead, c.isFlagged, c.isAnswered, c.isForwarded) !=
                (h.isRead, h.isFlagged, h.isAnswered, h.isForwarded)) {
          caughtUp[h.uid] = (
            isRead: h.isRead,
            isFlagged: h.isFlagged,
            isAnswered: h.isAnswered,
            isForwarded: h.isForwarded,
          );
        }
      } else if (c != null) {
        rows.add(c.toMailMessage(accountId: accountId, folderId: folderId));
      } else {
        missing.add(hit.uid);
      }
    }
    if (caughtUp.isNotEmpty) {
      try {
        await cache.updateFlags(accountId, path, caughtUp);
      } catch (_) {
        // The results are right either way; the next sync that reaches
        // the rows puts them right too.
      }
    }
    if (missing.isNotEmpty) {
      rows.addAll((await t.fetchHeadersByUids(path, missing)).map(row));
    }
    // As the server has them, but not as the person left them where a change
    // is waiting for the server: see [KeepsChangesForLater].
    final waiting = await _overlay(accountId);
    if (waiting.isEmpty) return rows;
    return [
      for (final r in rows)
        if (!waiting.hides(path, r.uid, r.messageId))
          _rowLaidOver(waiting, path, r),
    ];
  }

  /// The (account, folder path) pairs a scope covers.
  /// The folders a search looks in. Failures to list an account's folders
  /// go into [failures] rather than out, so the other accounts are still
  /// searched.
  Future<List<_SearchTarget>> _searchTargets(
    SearchScope scope,
    List<(Object, StackTrace)> failures,
  ) async {
    if (scope.folderId != null) {
      // All Mail searched on its own is searched whole: it is the folder
      // open, and everything in it is what is being looked through.
      final (accountId, path) = splitFolderId(scope.folderId!);
      return [
        (
          accountId: accountId,
          path: path,
          role: FolderRole.user,
          unlabelledOnly: false,
        ),
      ];
    }
    final accounts = [
      for (final a in accountStore.read())
        if (scope.accountId == null || a.id == scope.accountId) a,
    ];
    final targets = <_SearchTarget>[];
    for (final account in accounts) {
      List<RemoteFolder> remote;
      final cached = folderLists.read(account.id);
      if (cached != null) {
        remote = cached;
      } else {
        try {
          remote = await (await _transport(account.id)).listFolders();
        } catch (e, s) {
          // An unreachable account among them too: it was not searched, and
          // when none was, that is what the search has to say.
          failures.add((e, s));
          continue;
        }
      }
      final gmail = account.provider == MailProvider.gmail;
      for (final f in remote) {
        // Spam and Trash are not what "search my mail" means.
        if (f.role == FolderRole.junk || f.role == FolderRole.deleted) {
          continue;
        }
        // Gmail's All Mail is searched for the mail archived with no label
        // on it, which is there and nowhere else, and only for that. Asked
        // for everything, nearly every hit was a copy of the Inbox's or a
        // label's: a header fetched for each, for a row searchMessages
        // then dropped, and the copies filled its hundred hits before
        // older archived mail had a place. Starred and Important are
        // labels on mail All Mail has as well, so they would add nothing
        // but another search.
        if (gmail && f.isServerManaged) continue;
        targets.add((
          accountId: account.id,
          path: f.path,
          role: f.role,
          unlabelledOnly: gmail && f.role == FolderRole.archive,
        ));
      }
    }
    return targets;
  }

  /// Message ids grouped by the folder they live in, so one folder is one
  /// server round trip rather than one per message.
  static Map<String, List<int>> _groupByFolder(List<String> messageIds) {
    final byFolder = <String, List<int>>{};
    for (final id in messageIds) {
      final (folderId, uid) = splitMessageId(id);
      (byFolder[folderId] ??= []).add(uid);
    }
    return byFolder;
  }

  /// New mail in an Inbox from a blocked sender ([senderBlocks]), into the
  /// account's Junk folder as it arrives, before any list or notification
  /// has it: Outlook's Block Sender, carried out by the app. Mail that was
  /// there before, or put back since, is left where it is.
  ///
  /// Best-effort: a move that fails leaves the mail in the Inbox, and is
  /// logged rather than failing the sync it came with.
  Future<void> _junkBlocked(
    String accountId,
    ImapTransport t,
    String path,
    List<int> arrived,
  ) async {
    final blocks = senderBlocks?.call();
    if (blocks == null || blocks.isEmpty || arrived.isEmpty) return;
    try {
      final remote = folderLists.read(accountId) ?? await t.listFolders();
      if (!remote.any((f) => f.path == path && f.role == FolderRole.inbox)) {
        return;
      }
      final junk =
          remote.where((f) => f.role == FolderRole.junk).firstOrNull?.path;
      if (junk == null) return;
      final folderId = MailFolder.idFor(accountId, path);
      final blocked = <String>[];
      for (final uid in arrived) {
        final row = await cache.readMessage(accountId, path, uid);
        if (row != null && blocks.blocks(row.from.email)) {
          blocked.add(MailMessage.idFor(folderId, uid));
        }
      }
      if (blocked.isEmpty) return;
      await _moveMessages(blocked, MailFolder.idFor(accountId, junk),
          keep: false);
      debugPrint('[myemail] ${blocked.length} from blocked senders to Junk');
    } catch (e) {
      debugPrint('[myemail] could not move blocked mail to Junk: $e');
    }
  }

  final _meetingMail = StreamController<String>.broadcast();

  @override
  Stream<String> get meetingMailArrived => _meetingMail.stream;

  /// [accountId] said on [meetingMailArrived] where any of [arrived], the
  /// mail a sync of [path] has just found new, is meeting mail. From the
  /// rows the sync has just written, with nothing asked of the server, and
  /// only while something listens: the app does, the background does not.
  /// Best-effort, as junking a blocked sender's mail is.
  Future<void> _sayMeetingMail(
    String accountId,
    String path,
    List<int> arrived,
  ) async {
    if (arrived.isEmpty || !_meetingMail.hasListener) return;
    try {
      for (final uid in arrived) {
        final row = await cache.readMessage(accountId, path, uid);
        if (row != null && row.isMeeting) {
          _meetingMail.add(accountId);
          return;
        }
      }
    } catch (e) {
      debugPrint('[myemail] could not tell whether meeting mail came: $e');
    }
  }

  /// Whether [path] is Gmail's All Mail, which holds every message the
  /// account has whatever its labels. A message leaves it only by being
  /// deleted, so it is never moved out of it: an Archive undone is a copy
  /// back into the Inbox, which puts the Inbox label back. A move would
  /// take it out of All Mail too, which Gmail reads as a delete, and so
  /// the Undo of an Archive would have sent the message to Trash.
  Future<bool> _isAllMail(
    String accountId,
    ImapTransport t,
    String path,
  ) async {
    if (_providerFor(accountId) != MailProvider.gmail) return false;
    final remote = folderLists.read(accountId) ?? await t.listFolders();
    return remote.any((f) => f.path == path && f.role == FolderRole.archive);
  }

  Future<String?> _trashPath(String accountId, ImapTransport t) async {
    final remote = folderLists.read(accountId) ?? await t.listFolders();
    for (final f in remote) {
      if (f.role == FolderRole.deleted) return f.path;
    }
    return null;
  }

  /// Sync a folder only if something is already cached for it; an untouched
  /// folder is left to its first open.
  Future<void> _syncIfCached(
    String accountId,
    ImapTransport t,
    String path,
  ) async {
    if (await cache.readFolderState(accountId, path) == null) return;
    await _sync(accountId, t).sync(path);
  }

  /// [_syncIfCached] for the folder a move went to, begun now and not
  /// waited for.
  ///
  /// A move's answer has no need of it. Undo goes by the ids the server
  /// gave the mail where it landed, or finds it there by its Message-ID
  /// after a sync of its own, and a list of that folder, if one is open, is
  /// asked again anyway. Waited for, it held every delete's Undo back
  /// behind a whole sync of Trash, some ten requests on a Microsoft account.
  ///
  /// One at a time for each folder: a move that lands while one is under
  /// way has one more run after it, for all that landed meanwhile, rather
  /// than one each, which a run of deletes sent in a burst that Microsoft
  /// throttles. What does want it done waits with [_landed]: snoozed mail
  /// woken, which the background announces from its row; Undo, after it
  /// puts mail back; whatever takes mail out of that folder (see
  /// [_beforeMovingOut]); a sync of the folder by [_locate] or
  /// [loadMessages]; and [close] and whatever lets go of an account
  /// ([_landedFor]).
  void _syncBehind(String accountId, ImapTransport t, String path) {
    final folderId = MailFolder.idFor(accountId, path);
    if (_landing.containsKey(folderId)) {
      _landedAgain.add(folderId);
      return;
    }
    Future<void> run() async {
      do {
        _landedAgain.remove(folderId);
        try {
          await _syncIfCached(accountId, t, path);
        } catch (e) {
          // The destination catches up on its next sync.
          debugPrint('[myemail] $path not synced after a move: $e');
        }
      } while (_landedAgain.contains(folderId));
      _landing.remove(folderId);
    }

    _landing[folderId] = run();
  }

  /// Done when [folderId] has been synced since every move into it so far:
  /// see [_syncBehind]. Never throws.
  Future<void> _landed(String folderId) =>
      _landing[folderId] ?? Future<void>.value();

  /// [_landed] for every folder of [accountId], before its connection and
  /// sync are let go: one carrying on after would write rows into a cache
  /// already deleted, or connect again with the sign-in being replaced.
  Future<void> _landedFor(String accountId) => Future.wait([
        for (final MapEntry(:key, :value) in _landing.entries)
          if (splitFolderId(key).$1 == accountId) value,
      ]);

  /// [_landed] for [folderId] and every folder under it.
  Future<void> _landedUnder(String folderId) => Future.wait([
        for (final MapEntry(:key, :value) in _landing.entries)
          if (key == folderId || key.startsWith('$folderId/')) value,
      ]);

  /// Before mail is moved out of [path]: the sync behind a move into it
  /// done first, where it could write back a row for mail no longer there.
  ///
  /// That sync read the folder before the mail left, and wrote its row
  /// after the move had taken the cached one out: the message was back in
  /// the list, Trash say, until the folder next synced. Over IMAP only.
  /// Graph marks a number gone as its message moves away, and a sync's
  /// rows for it are left out (see GraphIdMap.forgetMoved), so a move there
  /// need not wait; a delete for good or an emptied folder marks nothing
  /// gone, and waits for [_landed] on every server. It costs nothing unless
  /// a sync behind a move into the folder is running.
  Future<void> _beforeMovingOut(
    String accountId,
    ImapTransport t,
    String path,
  ) async {
    if (t is GraphTransport) return;
    await _landed(MailFolder.idFor(accountId, path));
  }

  /// [flag] set or cleared on [messageIds], one call to the server per
  /// folder, and the cache told of each that changed. See
  /// [MailEngine.setMessagesRead] for what a failure throws.
  ///
  /// With [keep], what the server cannot be reached for is kept for later
  /// as [kind] (read or flagged by [flag] unless said), with [due] for a
  /// follow up, and counts as changed: it shows as asked from now on. So
  /// is all of it, unsent, where changes for the account are waiting
  /// already. See [KeepsChangesForLater].
  Future<void> _setFlagOn(
    List<String> messageIds,
    MessageFlag flag,
    bool set, {
    Future<void> Function(ImapTransport t, String path, List<int> uids)? store,
    bool keep = true,
    PendingKind? kind,
    DateTime? due,
  }) async {
    final keptAs = kind ??
        (flag == MessageFlag.seen ? PendingKind.read : PendingKind.flag);
    final changed = <String>[];
    final failed = <String>[];
    (Object, StackTrace)? first;
    for (final group in _groupByFolder(messageIds).entries) {
      final (accountId, path) = splitFolderId(group.key);
      if (keep && await _isWaiting(accountId)) {
        await _keepMarks(keptAs, accountId, path, group.value,
            wanted: set, due: due);
        changed.addAll(_idsIn(group.key, group.value));
        continue;
      }
      var stored = group.value;
      Object? failure;
      StackTrace? trace;
      try {
        final t = await _transport(accountId);
        if (store != null) {
          await store(t, path, group.value);
        } else {
          await t.storeFlag(path, uids: group.value, flag: flag, set: set);
        }
      } on FlaggedInPart catch (part, stack) {
        stored = part.stored;
        failure = part.cause;
        trace = stack;
      } catch (e, stack) {
        stored = const [];
        failure = e;
        trace = stack;
      }
      final went = stored.toSet();
      final left = [
        for (final uid in group.value)
          if (!went.contains(uid)) uid,
      ];
      changed.addAll(_idsIn(group.key, went));
      if (failure != null && left.isNotEmpty) {
        if (keep && serverOutOfReach(failure)) {
          await _keepMarks(keptAs, accountId, path, left,
              wanted: set, due: due);
          changed.addAll(_idsIn(group.key, left));
        } else {
          first ??= (failure, trace!);
          failed.addAll(_idsIn(group.key, left));
        }
      }

      final flags = <int, CachedFlags>{};
      for (final uid in went) {
        final cached = await cache.readMessage(accountId, path, uid);
        if (cached == null) continue;
        flags[uid] = (
          isRead: flag == MessageFlag.seen ? set : cached.isRead,
          isFlagged: flag == MessageFlag.flagged ? set : cached.isFlagged,
          isAnswered: cached.isAnswered,
          isForwarded: cached.isForwarded,
        );
      }
      if (flags.isNotEmpty) await cache.updateFlags(accountId, path, flags);
    }
    if (flag == MessageFlag.seen && set && changed.isNotEmpty) {
      _handled(changed.toSet().contains);
    }
    if (first == null) return;
    if (changed.isEmpty) Error.throwWithStackTrace(first.$1, first.$2);
    throw PartialFlagChange(failed: failed, cause: first.$1);
  }

  @override
  Future<String?> saveDraft(Draft draft) async {
    final account = accountStore.read().firstWhere(
          (a) => a.id == draft.accountId,
          orElse: () => throw StateError('Unknown account ${draft.accountId}'),
        );
    final draftsPath = await _folderPathForRole(account.id, FolderRole.drafts);
    if (draftsPath == null) {
      // Said rather than returned quietly. Compose closed on "Saved to
      // Drafts" when nothing had been saved anywhere, and the half-written
      // message was gone.
      throw SendFailed(
        'The app cannot find a Drafts folder for ${account.emailAddress}, so '
        'the message was not saved.',
      );
    }

    // Which reply or forward this is and the Message-ID of what it was
    // written from, to find that by when it is opened again. Here and not
    // in buildMimeMessage, so that what is sent never carries them. On
    // every build of the draft, the one with its pictures as parts below
    // too: without them a large reply was opened again as a new message.
    final own = draftOnlyHeaders(draft.kind, await _messageIdOfOriginal(draft));
    String render(Draft d) {
      final message = buildMimeMessage(draft: d, account: account);
      for (final MapEntry(:key, :value) in own.entries) {
        message.setHeader(key, value);
      }
      return message.renderMessage();
    }

    var mime = render(draft);
    final t = await _transport(account.id);
    // The pictures stay in the HTML as data, which the editor can show,
    // unless that is more than Microsoft takes in one piece. Past that the
    // files go up one by one after the text, and a picture in the HTML is
    // text: a reply quoting a few screenshots could not be saved at all, by
    // hand or as a safety copy. Then they go as parts, as a send has them,
    // and are put back as data when the draft is reopened.
    if (t is GraphTransport && !t.takesWhole(mime)) {
      mime = render(withPicturesAsParts(draft));
    }

    // Append before deleting the old copy. The other order loses the draft
    // outright if the append then fails, and a duplicate is a far better
    // failure than a message that no longer exists anywhere.
    await t.appendMessage(draftsPath, mime, draft: true);
    await _dropPreviousDraft(draft.savedAs);

    // Resync so the new copy is in the cache, then find it: APPEND does not
    // reliably report the UID it landed on, and UIDPLUS is not universal.
    //
    // Past the append the draft is saved, whatever happens here. A failure
    // to find it used to throw, and a reply from the shade, taking that for
    // "not saved", went round again and left a copy in Drafts each time.
    try {
      await _sync(account.id, t).sync(draftsPath);
      final newest = await cache.uidRange(account.id, draftsPath);
      if (newest == null) return null;
      return MailMessage.idFor(
        MailFolder.idFor(account.id, draftsPath),
        newest.max,
      );
    } catch (e) {
      debugPrint('[myemail] draft saved, but not found again: $e');
      return null;
    }
  }

  /// The `Message-ID` of the message [draft] answers or forwards, as the
  /// device holds it, or for a reply, the one it answers by, without its
  /// angle brackets. Null for a new message, and for a forward of a message
  /// the device no longer holds where the draft says it is.
  Future<String?> _messageIdOfOriginal(Draft draft) async {
    final original = draft.originalMessageId;
    if (original == null || draft.kind == ComposeKind.newMessage) return null;
    try {
      final (folderId, uid) = splitMessageId(original);
      final (accountId, path) = splitFolderId(folderId);
      final held = await cache.messageIdsFor(accountId, path, [uid]);
      if (held.isNotEmpty) return normaliseMessageId(held.first);
    } catch (e) {
      debugPrint('[myemail] the original of a draft was not found: $e');
    }
    return draft.kind == ComposeKind.forward
        ? null
        : normaliseMessageId(draft.inReplyTo);
  }

  @override
  Future<String?> messageWithId(
    String messageId, {
    required String accountId,
  }) async {
    final accounts = [
      accountId,
      for (final a in accountStore.read())
        if (a.id != accountId) a.id,
    ];
    for (final account in accounts) {
      final folders = [
        for (final f in folderLists.read(account) ?? const <RemoteFolder>[])
          if (f.role != FolderRole.drafts && f.role != FolderRole.deleted) f,
      ];
      for (final f in [
        ...folders.where((f) => f.role == FolderRole.inbox),
        ...folders.where((f) => f.role != FolderRole.inbox),
      ]) {
        // Held as the server gave it: bare from IMAP, and in its angle
        // brackets from Graph.
        final uids = await cache.uidsForMessageIds(account, f.path, {
          messageId,
          '<$messageId>',
        });
        if (uids.isEmpty) continue;
        return MailMessage.idFor(MailFolder.idFor(account, f.path), uids.first);
      }
    }
    return null;
  }

  /// On Microsoft one request for the whole mailbox. On Gmail All Mail is
  /// asked, which holds every label's mail, once. On another IMAP server
  /// each folder in turn until it is found.
  @override
  Future<String?> messageWithIdOnServer(
    String messageId, {
    required String accountId,
  }) async {
    final account = _accountFor(accountId);
    final t = await _transport(accountId);
    final remote = folderLists.read(accountId) ?? await t.listFolders();
    final folders = [
      for (final f in remote)
        if (f.role != FolderRole.drafts && f.role != FolderRole.deleted) f,
    ];
    String idIn(String path, int uid) =>
        MailMessage.idFor(MailFolder.idFor(accountId, path), uid);
    if (t is GraphTransport) {
      final kept = {for (final f in folders) f.path};
      final inbox = {
        for (final f in folders)
          if (f.role == FolderRole.inbox) f.path,
      };
      final found = [
        for (final h in await t.whereMessageId(messageId))
          if (kept.contains(h.path)) h,
      ]..sort((a, b) =>
          (inbox.contains(a.path) ? 0 : 1) - (inbox.contains(b.path) ? 0 : 1));
      return found.isEmpty ? null : idIn(found.first.path, found.first.uid);
    }
    final allMail = account.provider == MailProvider.gmail
        ? folders.where((f) => f.role == FolderRole.archive).firstOrNull
        : null;
    for (final f in allMail != null
        ? [allMail]
        : [
            ...folders.where((f) => f.role == FolderRole.inbox),
            ...folders.where((f) => f.role != FolderRole.inbox),
          ]) {
      final uids = await t.uidsWithMessageId(f.path, messageId);
      if (uids.isNotEmpty) return idIn(f.path, uids.first);
    }
    return null;
  }

  @override
  Future<void> discardDraft(String savedAs) => _dropPreviousDraft(savedAs);

  /// Remove the copy a draft was opened from, so saving twice does not leave
  /// two. Best-effort: a draft that failed to delete is untidy, not broken.
  Future<void> _dropPreviousDraft(String? savedAs) async {
    if (savedAs == null) return;
    try {
      final (folderId, uid) = splitMessageId(savedAs);
      final (accountId, path) = splitFolderId(folderId);
      final t = await _transport(accountId);
      await t.storeFlag(path, uids: [uid], flag: MessageFlag.deleted, set: true);
      await t.expunge(path);
      await cache.deleteUids(accountId, path, {uid});
    } catch (_) {
      // Already gone, or the server refused. Either way the new copy is safe.
    }
  }

  @override
  Future<void> sendDraft(Draft draft, {void Function()? onAccepted}) async {
    if (!draft.hasRecipients) {
      throw const SendFailed('Add at least one recipient.');
    }
    final account = accountStore.read().firstWhere(
          (a) => a.id == draft.accountId,
          orElse: () => throw StateError('Unknown account ${draft.accountId}'),
        );
    // Each part timed, and said in the log: a send that took ten seconds
    // can then be read off the phone, and the slow part seen.
    final timing = SendTiming(
      _sendKind(account),
      attachments: draft.attachments.length,
    );
    final em.MimeMessage message;
    try {
      final credentials = await timing.time(
        'credentials',
        () => _credentialsFor(account),
      );
      // Pictures kept in the HTML as data, a signature's logo above all, go
      // out as parts of their own, which Gmail and Outlook show and a data:
      // picture they do not. Here, so both routes below have it.
      final outgoing = withPicturesAsParts(draft);
      message = await timing.time(
        'building',
        () async => buildMimeMessage(draft: outgoing, account: account),
      );
      await _send(
        account,
        _timedTokens(credentials, timing),
        message,
        draft: outgoing,
        timing: timing,
      );
    } catch (e) {
      timing.failed(e);
      rethrow;
    }
    timing.accepted();

    // Said now: the rest is tidying up after a message that has gone, and
    // waiting on it (the Drafts copy and the marks share Gmail's one IMAP
    // connection with sync) made a send look as slow as all of it. What
    // is told cannot make the send fail.
    try {
      onAccepted?.call();
    } catch (e) {
      debugPrint('[myemail] after a send was accepted: ${e.runtimeType}');
    }

    // It is away, so the copy in Drafts is now a duplicate of sent mail.
    if (draft.savedAs != null) {
      await timing.time(
        'drafts copy',
        () => _dropPreviousDraft(draft.savedAs),
      );
    }

    // Gmail and Graph file sent mail into Sent themselves, so appending
    // would leave two copies. The check is per provider for one that does
    // not.
    if (_needsSentCopy(account.provider)) {
      await timing.time('sent copy', () async {
        final sentPath = await _folderPathForRole(account.id, FolderRole.sent);
        if (sentPath == null) return;
        try {
          final t = await _transport(account.id);
          await t.appendMessage(sentPath, message.renderMessage());
        } catch (_) {
          // The message is already away; failing to file a copy is not
          // worth telling the user the send failed.
        }
      });
    }

    // What it replied to or passed on, marked so the arrow shows beside it
    // here and in every other mail app.
    if (_marksFor(draft)) {
      await timing.time('marks', () => _markOriginals(draft));
    }
    timing.done();
  }

  /// What sort of account [account] is, and which way its mail goes, for
  /// the log of a send: no address.
  String _sendKind(Account account) {
    final shared = account.isShared ? ' shared' : '';
    final route = account.provider == MailProvider.outlook &&
            account.authMethod == AuthMethod.oauth &&
            senderFactory == null
        ? 'Graph'
        : 'SMTP';
    return '${account.provider.name}$shared over $route';
  }

  /// [credentials] with each token fetch timed, for the log of a send.
  static MailCredentials _timedTokens(
    MailCredentials credentials,
    SendTiming timing,
  ) =>
      switch (credentials) {
        OAuthCredentials(:final accessToken) => OAuthCredentials(
            ({bool force = false}) => timing.time(
              SendTiming.token,
              () => accessToken(force: force),
            ),
          ),
        _ => credentials,
      };

  /// Whether [draft] has anything to mark once it is away: what it replied
  /// to or forwarded, or a message it carries whole.
  static bool _marksFor(Draft draft) =>
      (draft.originalMessageId != null &&
          draft.kind != ComposeKind.newMessage) ||
      draft.attachments.any((a) => a.forwardedMessageId != null);

  /// Mark what [draft] replied to or forwarded, now that it is away: the
  /// message it was written from, and each message it carries whole as an
  /// attachment.
  ///
  /// On the server, then in the cache, so a list drawn again shows the mark
  /// at once rather than after the next sync. Never throws: the message has
  /// gone, and a mark that could not be made is no reason to say it has not.
  Future<void> _markOriginals(Draft draft) async {
    final original = draft.originalMessageId;
    if (original != null && draft.kind != ComposeKind.newMessage) {
      await _markOriginal(original, draft.kind);
    }
    final forwarded = {
      for (final a in draft.attachments) ?a.forwardedMessageId,
    };
    for (final messageId in forwarded) {
      await _markOriginal(messageId, ComposeKind.forward);
    }
  }

  Future<void> _markOriginal(String messageId, ComposeKind kind) async {
    final forward = kind == ComposeKind.forward;
    try {
      final (folderId, uid) = splitMessageId(messageId);
      final (accountId, path) = splitFolderId(folderId);
      final t = await _transport(accountId);
      if (forward) {
        await t.markForwarded(path, uid);
      } else {
        await t.markAnswered(path, uid, toAll: kind == ComposeKind.replyAll);
      }
      final cached = await cache.readMessage(accountId, path, uid);
      if (cached == null) return;
      // Written as the server now has it. Exchange keeps only what was done
      // last, so there the other mark goes; IMAP keeps both.
      final keepsOther = t.keepsBothMarks;
      await cache.updateFlags(accountId, path, {
        uid: (
          isRead: cached.isRead,
          isFlagged: cached.isFlagged,
          isAnswered: !forward || (keepsOther && cached.isAnswered),
          isForwarded: forward || (keepsOther && cached.isForwarded),
        ),
      });
    } catch (e) {
      debugPrint('[myemail] could not mark $messageId '
          '${forward ? 'forwarded' : 'answered'}: $e');
    }
  }

  /// Whether the app must file its own copy of a sent message.
  ///
  /// Both providers we support file it themselves, so appending would leave
  /// two copies of everything in Sent. Gmail has always done this for mail
  /// submitted over SMTP. Microsoft does it for mail sent through Graph,
  /// which is the path this app uses for it.
  ///
  /// If a sent message ever fails to appear in Sent for some provider, this
  /// is the switch: return true for it and the engine appends the copy
  /// itself.
  static bool _needsSentCopy(MailProvider provider) => switch (provider) {
        MailProvider.gmail => false,
        MailProvider.outlook => false,
      };

  Future<String?> _folderPathForRole(String accountId, FolderRole role) async {
    final remote = folderLists.read(accountId);
    if (remote == null) return null;
    for (final f in remote) {
      if (f.role == role) return f.path;
    }
    return null;
  }

  /// Put the message on the wire by whichever route the provider actually
  /// supports.
  ///
  /// Microsoft goes through Graph. SMTP submission is off by default for every
  /// tenant, Microsoft recommends against turning it on, and a tenant with
  /// security defaults enabled blocks it outright — so an app that only speaks
  /// SMTP cannot send from a work mailbox at all, and often not from a
  /// personal one either.
  ///
  /// Gmail stays on SMTP, where an app password works and there is nothing to
  /// gain from changing it.
  Future<void> _send(
    Account account,
    MailCredentials credentials,
    em.MimeMessage message, {
    Draft? draft,
    SendTiming? timing,
  }) async {
    // A send puts a copy in Sent Items and may take the draft out of
    // Drafts, by a route of its own: the listing that follows it must not
    // be one begun before (see GraphTransport.listFolders).
    Future<void> server(Future<void> Function() send) => _changing(
          account.id,
          () => timing == null ? send() : timing.time('server', send),
        );

    final injected = senderFactory?.call(account, credentials);
    if (injected != null) return server(() => injected.send(message));

    if (account.provider == MailProvider.outlook &&
        credentials is OAuthCredentials) {
      final sender = graphSenderFactory?.call(account, credentials) ??
          GraphSender(
            // The credentials' own, which is this account's token, timed
            // where the send is.
            accessToken: credentials.accessToken,
            mailbox: account.isShared ? account.emailAddress : null,
          );
      if (draft == null) return server(() => sender.send(message));
      // The draft, not just the built message: a message too large to post
      // in one request has to be assembled on the server from its parts,
      // and the parts are in the draft.
      final threadHeaders = timing == null
          ? await _threadHeaders(account, draft)
          : await timing.time(
              'threading',
              () => _threadHeaders(account, draft),
            );
      return server(() => sender.sendDraft(
            draft: draft,
            account: account,
            threadHeaders: threadHeaders,
          ));
    }

    return server(() => SmtpSender.forProvider(
          provider: account.provider,
          user: account.emailAddress,
          credentials: credentials,
        ).send(message));
  }

  /// Outlook's `Thread-Index` and `Thread-Topic` for a reply or forward of
  /// a message in the same Microsoft mailbox, made from the original's own
  /// index, so Exchange files it in the original's conversation. Without
  /// them every reply sent from here began a conversation of its own, in
  /// Outlook too. Empty for a new message, a reply from another account,
  /// and whenever the original cannot be asked: the message still goes,
  /// only as it went before.
  Future<Map<String, String>> _threadHeaders(
    Account account,
    Draft draft,
  ) async {
    final original = draft.originalMessageId;
    if (original == null || draft.kind == ComposeKind.newMessage) {
      return const {};
    }
    try {
      final (folderId, uid) = splitMessageId(original);
      final (accountId, path) = splitFolderId(folderId);
      if (accountId != account.id) return const {};
      final t = await _transport(accountId);
      if (t is! GraphTransport) return const {};
      final parent = await t.conversationIndexOf(path, uid);
      final index =
          parent == null ? null : replyThreadIndex(parent, DateTime.now());
      if (index == null) return const {};
      return {
        'Thread-Index': index,
        'Thread-Topic': threadTopic(draft.subject),
      };
    } catch (e) {
      debugPrint('[myemail] could not keep the reply in its thread: $e');
      return const {};
    }
  }

  // --- changes kept for later ---------------------------------------------

  /// Told when a change could not reach its server and was kept for later
  /// (see [KeepsChangesForLater]), so that something sends it even when
  /// neither the app nor a background pass is running: both send what is
  /// waiting as they go.
  final void Function()? onChangesWaiting;

  /// The time, for when a change was made and how long it has waited.
  /// Set by tests.
  final DateTime Function() _clock;

  static final _random = Random();

  /// How long a change kept for later waits before it is sent, at least:
  /// see [changesHeldFor].
  static const holdFor = changesHeldFor;

  /// How long a sender may hold changes before another takes them over: a
  /// send cut off with the process that ran it.
  static const claimLapses = Duration(minutes: 5);

  /// How long a change may wait for its server before it is given up on.
  static const waitAtMost = Duration(days: 3);

  /// How often, and how far apart, Undo looks for changes a sender holds
  /// to be let go: see [_takeBack].
  static const _takeBackLooks = 40;
  static const _takeBackPause = Duration(milliseconds: 500);

  /// What the changes waiting for [accountId]'s server make of its mail,
  /// to lay over the cache wherever it is read.
  Future<WaitingOverlay> _overlay(String accountId) async {
    try {
      return WaitingOverlay(await cache.readPending(accountId: accountId));
    } catch (e) {
      debugPrint('[myemail] changes waiting not read: $e');
      return WaitingOverlay.none;
    }
  }

  /// [m] marked as the changes waiting for it say.
  static CachedMessage _laidOver(
    WaitingOverlay waiting,
    String path,
    CachedMessage m,
  ) {
    if (waiting.isEmpty) return m;
    final read = waiting.readOf(path, m.uid, m.messageId);
    final flagged = waiting.flaggedOf(path, m.uid, m.messageId);
    if (read == null && flagged == null) return m;
    return m.copyWith(isRead: read, isFlagged: flagged);
  }

  static MailMessage _rowLaidOver(
    WaitingOverlay waiting,
    String path,
    MailMessage m,
  ) {
    if (waiting.isEmpty) return m;
    final read = waiting.readOf(path, m.uid, m.messageId);
    final flagged = waiting.flaggedOf(path, m.uid, m.messageId);
    if (read == null && flagged == null) return m;
    return m.copyWith(isRead: read, isFlagged: flagged);
  }

  /// The messages of [accountId] flagged here while their server was out
  /// of reach, which the cache, as the server last said, has as not
  /// flagged, and nothing else reads as flagged.
  Future<List<({String path, CachedMessage message})>> _flaggedHere(
    String accountId, {
    WaitingOverlay? waiting,
  }) async {
    final changes = waiting ?? await _overlay(accountId);
    return [
      for (final path in changes.touched.keys)
        for (final c in await cache.readHeaders(
          accountId,
          path,
          [...changes.flaggedIn(path)],
        ))
          if (!c.isFlagged)
            (path: path, message: _laidOver(changes, path, c)),
    ];
  }

  /// What the changes waiting for [accountId]'s server do to each folder's
  /// counts meanwhile, by path: the server counts the folder as it was.
  Future<Map<String, ({int unread, int total})>> _waitingCounts(
    String accountId,
  ) async {
    final waiting = await _overlay(accountId);
    if (waiting.isEmpty) return const {};
    final counts = <String, ({int unread, int total})>{};
    try {
      for (final MapEntry(key: path, value: uids) in waiting.touched.entries) {
        var unread = 0;
        var total = 0;
        for (final c in await cache.readHeaders(accountId, path, [...uids])) {
          final change =
              waiting.countChange(path, c.uid, c.isRead, c.messageId);
          unread += change.unread;
          total += change.total;
        }
        if (unread != 0 || total != 0) {
          counts[path] = (unread: unread, total: total);
        }
      }
    } catch (e) {
      debugPrint('[myemail] counts of changes waiting not read: $e');
    }
    return counts;
  }

  /// Whether changes for [accountId] are waiting for its server, in which
  /// case a new one waits behind them rather than going first: the server
  /// has them in the order they were made.
  Future<bool> _isWaiting(String accountId) async {
    try {
      return (await cache.readPending(accountId: accountId)).isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<Map<int, String>> _messageIdsOf(
    String accountId,
    String path,
    List<int> uids,
  ) async =>
      {
        for (final c in await cache.readHeaders(accountId, path, uids))
          if (c.messageId case final id? when id.isNotEmpty) c.uid: id,
      };

  /// [uids] of [path] kept for later as [kind], into [toPath], and the
  /// move the caller is told of: one that went no further than here.
  Future<MessageMove> _keepMoves(
    PendingKind kind,
    String accountId,
    String path,
    List<int> uids, {
    required String toPath,
  }) async {
    final folderId = MailFolder.idFor(accountId, path);
    final headers = await _messageIdsOf(accountId, path, uids);
    final action =
        await _keep(kind, accountId, path, uids, headers, toPath: toPath);
    // Dealt with, as far as anyone looking can tell.
    _handled(_uidsIn(folderId, uids));
    return MessageMove(
      fromFolderId: folderId,
      toFolderId: MailFolder.idFor(accountId, toPath),
      movedIds: const [],
      messageIds: [for (final uid in uids) ?headers[uid]],
      waiting: _idsIn(folderId, uids),
      action: action,
    );
  }

  Future<void> _keepMarks(
    PendingKind kind,
    String accountId,
    String path,
    List<int> uids, {
    required bool wanted,
    DateTime? due,
  }) async {
    await _keep(
      kind,
      accountId,
      path,
      uids,
      await _messageIdsOf(accountId, path, uids),
      wanted: wanted,
      due: due,
    );
  }

  /// Keep a change for each of [uids], under one action's name, which is
  /// answered, and say that something is waiting.
  Future<String> _keep(
    PendingKind kind,
    String accountId,
    String path,
    List<int> uids,
    Map<int, String> headers, {
    String? toPath,
    bool? wanted,
    DateTime? due,
  }) async {
    final madeAt = _clock();
    final action = '${madeAt.microsecondsSinceEpoch.toRadixString(36)}-'
        '${_random.nextInt(1 << 30).toRadixString(36)}';
    final validity = (await cache.readFolderState(accountId, path))?.uidValidity;
    await cache.addPending([
      for (final uid in uids)
        PendingChange(
          accountId: accountId,
          path: path,
          uid: uid,
          uidValidity: validity,
          messageId: headers[uid],
          kind: kind,
          toPath: toPath,
          wanted: wanted,
          due: due,
          action: action,
          madeAt: madeAt,
        ),
    ]);
    debugPrint('[myemail] ${uids.length} ${kind.name} in $path kept for '
        'later: the server is out of reach');
    try {
      onChangesWaiting?.call();
    } catch (e) {
      debugPrint('[myemail] could not ask for the changes to be sent: $e');
    }
    return action;
  }

  /// A move kept for later, taken back. What has not gone is simply not
  /// sent, and is in its folder again. What a sender holds is waited for,
  /// and what went meanwhile is moved back from where it went.
  Future<void> _takeBack(MessageMove move) async {
    final action = move.action;
    if (action == null) return;
    var taken = 0;
    for (var looks = 0;; looks++) {
      final now = _clock();
      final (taken: back, :going) = await cache.cancelPending(
        action,
        staleBefore: now.subtract(claimLapses),
      );
      taken += back.length;
      if (going == 0) break;
      if (looks >= _takeBackLooks) {
        throw const ConnectionFailed(
          'Those messages are on their way to the server right now. Try '
          'again in a moment.',
        );
      }
      await Future<void>.delayed(_takeBackPause);
    }
    if (taken >= move.waiting.length) return;
    // Sent before the Undo: put back as any move is. The ones taken back
    // are where they were, not where the move went, so looking there by
    // Message-ID finds only the ones that went.
    if (move.fromFolderId == move.toFolderId) {
      throw const ConnectionFailed(
        'It had been deleted for good by then, so it cannot be put back.',
      );
    }
    final ids = await _locate(move.toFolderId, move.messageIds);
    if (ids.isEmpty) {
      throw const ConnectionFailed(
        'Those messages could not be found to put back.',
      );
    }
    await _moveMessages(ids, move.fromFolderId, keep: false);
    // As [undoMoves] does: the lists draw what the device has first.
    await _landed(move.fromFolderId);
  }

  @override
  Future<Map<String, int>> changesWaiting() async {
    final counts = <String, int>{};
    try {
      for (final c in await cache.readPending()) {
        counts[c.accountId] = (counts[c.accountId] ?? 0) + 1;
      }
    } catch (e) {
      debugPrint('[myemail] changes waiting not read: $e');
    }
    return counts;
  }

  @override
  Future<SentChanges> sendWaitingChanges({bool evenJustMade = false}) =>
      _sendWaiting(evenJustMade: evenJustMade);

  /// [sendWaitingChanges]; with [accountId], that account's alone.
  Future<SentChanges> _sendWaiting({
    required bool evenJustMade,
    String? accountId,
  }) async {
    final now = _clock();
    final by = 'send-${now.microsecondsSinceEpoch}-${_random.nextInt(1 << 30)}';
    List<PendingChange> taken;
    try {
      taken = await cache.claimPending(
        by: by,
        madeBefore: evenJustMade ? now : now.subtract(holdFor),
        staleBefore: now.subtract(claimLapses),
        now: now,
        accountId: accountId,
      );
    } catch (e) {
      debugPrint('[myemail] changes waiting not read: $e');
      return const SentChanges();
    }
    var sent = 0;
    var failed = 0;
    final folders = <String>{};
    // Accounts with a change that could not go this time: their later
    // changes are let go of untried, to wait behind it, so that the server
    // has them in the order they were made. A mark sent after the move made
    // later would land on nothing, and two marks of one message, sent out
    // of order, would leave it as the earlier one asked.
    final stuck = <String>{};
    for (final run in _runsOf(taken)) {
      final account = run.first.accountId;
      final ids = [for (final c in run) c.id];
      try {
        if (stuck.contains(account)) {
          await cache.unclaimPending(ids, by: by);
          continue;
        }
        // Still this sender's: a send that ran long past the time a hold
        // lapses has lost what another sender took over meanwhile.
        final mine = await cache.renewPending(by, _clock());
        if (!ids.every(mine.contains)) {
          stuck.add(account);
          await cache.unclaimPending(ids, by: by);
          continue;
        }
        final done = await _sendRun(run, now, folders, by);
        sent += done.sent;
        failed += done.failed;
        if (done.waiting > 0) stuck.add(account);
      } catch (e) {
        // The database, most likely. Nothing is given up for that, and the
        // account's later changes wait behind these.
        debugPrint('[myemail] changes waiting not sent: $e');
        stuck.add(account);
        try {
          await cache.unclaimPending(ids, by: by);
        } catch (_) {
          // Its hold lapses, and another sender takes it then.
        }
      }
    }
    var waiting = 0;
    try {
      waiting = (await cache.readPending(accountId: accountId)).length;
    } catch (_) {
      // Not known; nothing is said to be waiting.
    }
    if (taken.isNotEmpty) {
      debugPrint('[myemail] changes kept for later: $sent sent, $failed '
          'given up, $waiting waiting');
    }
    return SentChanges(
      sent: sent,
      waiting: waiting,
      failed: failed,
      folders: folders,
    );
  }

  /// [changes] in runs that go to the server together: one after another,
  /// of one folder, doing the same. No more than that, so that nothing is
  /// sent ahead of a change made before it.
  static List<List<PendingChange>> _runsOf(List<PendingChange> changes) {
    final runs = <List<PendingChange>>[];
    for (final c in changes) {
      if (runs.isNotEmpty && runs.last.first.sentWith == c.sentWith) {
        runs.last.add(c);
      } else {
        runs.add([c]);
      }
    }
    return runs;
  }

  /// One run to the server, and each change of it settled: dropped where it
  /// went, waiting on where the server is still out of reach, given up on
  /// where it refused (see [_settle]). The folders whose lists are out of
  /// date now go in [folders]. Throws only what the database throws.
  Future<({int sent, int failed, int waiting})> _sendRun(
    List<PendingChange> run,
    DateTime now,
    Set<String> folders,
    String by,
  ) async {
    final first = run.first;
    final folderId = MailFolder.idFor(first.accountId, first.path);
    final List<PendingChange> ready;
    var failed = 0;
    var waiting = 0;
    try {
      final found = await _stillThere(run);
      ready = found.ready;
      if (found.lost.isNotEmpty) {
        final settled = await _settle(
          found.lost,
          const ConnectionFailed(
            'That message could not be found again: its folder was '
            'renumbered on the server.',
          ),
          now,
          folders,
          by,
        );
        failed += settled.failed;
      }
    } catch (e) {
      // Its folder could not be asked: out of reach, which waits, or gone
      // from the server, which is given up on.
      final settled = await _settle(run, e, now, folders, by);
      return (sent: 0, failed: settled.failed, waiting: settled.waiting);
    }
    if (ready.isEmpty) return (sent: 0, failed: failed, waiting: 0);

    var left = ready;
    Object? error;
    try {
      await _carryOut(first, _idsIn(folderId, [for (final c in ready) c.uid]));
      left = const [];
    } on PartialMove catch (part) {
      final went = part.moved.toSet();
      left = [
        for (final c in ready)
          if (!went.contains(MailMessage.idFor(folderId, c.uid))) c,
      ];
      error = part.cause;
    } on PartialFlagChange catch (part) {
      final refused = part.failed.toSet();
      left = [
        for (final c in ready)
          if (refused.contains(MailMessage.idFor(folderId, c.uid))) c,
      ];
      error = part.cause;
    } catch (e) {
      error = e;
    }
    final kept = left.toSet();
    final gone = [
      for (final c in ready)
        if (!kept.contains(c)) c,
    ];
    await cache.dropPending([for (final c in gone) c.id]);
    if (gone.isNotEmpty) {
      folders.add(folderId);
      if (first.toPath case final to?) {
        folders.add(MailFolder.idFor(first.accountId, to));
      }
    }
    if (left.isNotEmpty) {
      final settled =
          await _settle(left, error ?? 'Not sent.', now, folders, by);
      failed += settled.failed;
      waiting += settled.waiting;
    }
    return (sent: gone.length, failed: failed, waiting: waiting);
  }

  /// What [change] asks of its server, for [ids] of its folder, done as it
  /// would have been had the server answered when it was made.
  Future<void> _carryOut(PendingChange change, List<String> ids) =>
      switch (change.kind) {
        PendingKind.delete => _deleteMessages(ids, keep: false),
        PendingKind.move => _moveMessages(
            ids,
            MailFolder.idFor(change.accountId, change.toPath ?? change.path),
            keep: false,
          ),
        PendingKind.read =>
          _setFlagOn(ids, MessageFlag.seen, change.wanted ?? true, keep: false),
        PendingKind.flag => _setFlagOn(
            ids, MessageFlag.flagged, change.wanted ?? true,
            keep: false),
        PendingKind.followUp => _followUp(
            ids,
            due: change.due,
            complete: change.wanted == false,
            keep: false,
          ),
      };

  /// Whether a change that [error] stopped can wait for another try: the
  /// server out of reach, or a sign-in that wants renewing, which signing
  /// in again mends. Not a refusal, nor an account without the right to do
  /// it ([AccessDenied]), which no amount of waiting changes.
  static bool _canWaitFor(Object error) =>
      serverOutOfReach(error) || (error is NeedsSignIn && error is! AccessDenied);

  /// [changes] not sent because of [error]: waiting on where it can wait
  /// ([_canWaitFor]), and given up on where the server refused, or once
  /// they have waited [waitAtMost]. Given up on, a change is no longer laid
  /// over its message, which shows as the server has it again.
  Future<({int failed, int waiting})> _settle(
    List<PendingChange> changes,
    Object error,
    DateTime now,
    Set<String> folders,
    String by,
  ) async {
    final said = error is ReadableError ? error.message : '$error';
    final canWait = _canWaitFor(error);
    final tooOld = now.subtract(waitAtMost);
    final waitOn = [
      for (final c in changes)
        if (canWait && !c.madeAt.isBefore(tooOld)) c,
    ];
    final giveUp = [
      for (final c in changes)
        if (!waitOn.contains(c)) c,
    ];
    await cache.releasePending([for (final c in waitOn) c.id],
        by: by, error: said, now: now);
    if (giveUp.isNotEmpty) {
      await cache.releasePending(
        [for (final c in giveUp) c.id],
        by: by,
        error: canWait
            ? 'It waited ${waitAtMost.inDays} days for the server, which '
                'last said: $said'
            : said,
        now: now,
        failed: true,
      );
      for (final c in giveUp) {
        folders.add(MailFolder.idFor(c.accountId, c.path));
      }
    }
    return (failed: giveUp.length, waiting: waitOn.length);
  }

  /// The changes of [run] whose numbers still mean their messages, as the
  /// server says now (its UIDVALIDITY, asked of it, not of the cache, which
  /// a sync may not have brought up to date); where the folder's numbers
  /// have been dealt out afresh since one was made, the cache brought up to
  /// them and the message found again by its Message-ID; and those that
  /// cannot be found, which are not sent: their number is another
  /// message's now. Throws where the folder cannot be asked.
  Future<({List<PendingChange> ready, List<PendingChange> lost})> _stillThere(
    List<PendingChange> run,
  ) async {
    final first = run.first;
    final t = await _transport(first.accountId);
    final current = (await t.selectFolder(first.path)).uidValidity;
    final ready = <PendingChange>[];
    final again = <PendingChange>[];
    for (final c in run) {
      if (c.uidValidity == null || c.uidValidity == current) {
        ready.add(c);
      } else {
        again.add(c);
      }
    }
    if (again.isEmpty) return (ready: ready, lost: const <PendingChange>[]);
    final cached =
        (await cache.readFolderState(first.accountId, first.path))?.uidValidity;
    if (cached != current) await _sync(first.accountId, t).sync(first.path);
    final known = {
      for (final c in again) ?c.messageId,
    };
    final found = {
      for (final h in await cache.readHeaders(
        first.accountId,
        first.path,
        await cache.uidsForMessageIds(first.accountId, first.path, known),
      ))
        ?h.messageId: h.uid,
    };
    final lost = <PendingChange>[];
    for (final c in again) {
      final uid = c.messageId == null ? null : found[c.messageId];
      if (uid == null) {
        lost.add(c);
        continue;
      }
      await cache.renumberPending(c.id, uid, current);
      ready.add(c.copyWith(uid: uid));
    }
    return (ready: ready, lost: lost);
  }

  @override
  Future<List<FailedChange>> takeFailedChanges() async {
    final List<PendingChange> failed;
    try {
      failed = await cache.takeFailedPending();
    } catch (e) {
      debugPrint('[myemail] changes given up on not read: $e');
      return const [];
    }
    final byAction = <String, List<PendingChange>>{};
    for (final c in failed) {
      (byAction[c.action] ??= []).add(c);
    }
    Future<String?> subjectOf(PendingChange c) async {
      try {
        return (await cache.readMessage(c.accountId, c.path, c.uid))?.subject;
      } catch (_) {
        return null;
      }
    }

    return [
      for (final changes in byAction.values)
        FailedChange(
          accountId: changes.first.accountId,
          kind: changes.first.kind,
          count: changes.length,
          fromFolderId:
              MailFolder.idFor(changes.first.accountId, changes.first.path),
          toFolderId: switch (changes.first.toPath) {
            final to? => MailFolder.idFor(changes.first.accountId, to),
            null => null,
          },
          reason: changes.last.error ?? 'The server would not take it.',
          wanted: changes.first.wanted,
          subject: changes.length == 1 ? await subjectOf(changes.first) : null,
        ),
    ];
  }

  // --- plumbing --------------------------------------------------------------

  /// The account's connection, made once however many ask at the same time.
  ///
  /// At start-up the folder tree and the message list ask for the same
  /// account together. Each used to find none, build its own and log in,
  /// and the second replaced the first in [_transports], so the first stayed
  /// open where [close] could never reach it. Everyone asking while one is
  /// being made now waits for that one.
  Future<ImapTransport> _transport(String accountId) async {
    final existing = _transports[accountId];
    if (existing != null) return existing;
    // A block, not an arrow: remove() hands back this very future, and
    // whenComplete would then wait on itself for ever.
    return _opening[accountId] ??= _open(accountId).whenComplete(() {
      _opening.remove(accountId);
    });
  }

  Future<ImapTransport> _open(String accountId) async {
    final account = accountStore.read().firstWhere(
          (a) => a.id == accountId,
          orElse: () => throw StateError('Unknown account $accountId'),
        );
    return _transports[accountId] =
        _transportFactory(account, await _credentialsFor(account));
  }

  /// Which service an account talks to, for the folder mapping.
  ///
  /// Gmail if the account has gone missing, which cannot normally happen:
  /// this is only reached for an account whose folders are being listed. The
  /// fallback keeps a folder list rendering rather than throwing from a
  /// mapping function.
  MailProvider _providerFor(String accountId) =>
      accountStore
          .read()
          .where((a) => a.id == accountId)
          .firstOrNull
          ?.provider ??
      MailProvider.gmail;

  /// How this account signs in, ready to be used when a connection opens.
  ///
  /// The OAuth branch reads nothing now on purpose. A token fetched here
  /// would be stale by the time a long-lived transport reconnected hours
  /// later, so what the transport gets is the means of asking, and the
  /// asking happens per connection.
  Future<MailCredentials> _credentialsFor(Account account) async {
    switch (account.authMethod) {
      case AuthMethod.oauth:
        return OAuthCredentials(
          ({bool force = false}) => _tokenFor(account, force: force),
        );
      case AuthMethod.appPassword:
        final secret = await credentialStore.readSecret(account.id);
        if (secret == null) {
          throw AuthenticationFailed(
            'No password is stored for ${account.emailAddress}. '
            'Remove the account and add it again.',
          );
        }
        return PasswordCredentials(secret);
    }
  }

  /// The token [account]'s mail is reached with: its own, or a shared
  /// mailbox's owner's, asked for with the shared-mailbox permissions by
  /// name, so an owner that has not allowed them reads as needing consent.
  Future<String> _tokenFor(Account account, {bool force = false}) {
    final via = account.sharedVia;
    return via == null
        ? oauthTokens.accessToken(account.id, force: force)
        : oauthTokens.accessToken(
            via,
            force: force,
            scopes: MicrosoftOAuth.sharedMailboxScopes,
          );
  }

  FolderSync _sync(String accountId, ImapTransport transport) =>
      _syncs.putIfAbsent(
        accountId,
        () => FolderSync(transport: transport, store: cache, accountId: accountId),
      );
}

/// What one folder's part of a move did: where it landed, what went, and
/// what stopped the rest; see [CachedImapEngine._moveGroup].
typedef _Moved = ({
  List<int>? landed,
  ({List<int> uids, List<String> headers}) moved,
  Object? stopped,
});

/// One folder a search looks in, and whether only the mail no other folder
/// holds is wanted of it (see [ImapTransport.searchUids]).
typedef _SearchTarget = ({
  String accountId,
  String path,
  FolderRole role,
  bool unlabelledOnly,
});

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:myemail/data/account_store.dart';
import 'package:myemail/data/auth/oauth_token.dart';
import 'package:myemail/data/cache/cache_store.dart';
import 'package:myemail/data/compose/graph_sender.dart';
import 'package:myemail/data/credential_store.dart';
import 'package:myemail/data/graph/graph_calendar_api.dart';
import 'package:myemail/data/graph/graph_id_map.dart';
import 'package:myemail/data/graph/graph_log_path.dart';
import 'package:myemail/data/graph/graph_mail_api.dart';
import 'package:myemail/data/graph/graph_transport.dart';
import 'package:myemail/data/graph/well_known_folder_store.dart';
import 'package:myemail/data/imap/cached_imap_engine.dart';
import 'package:myemail/data/mail_engine.dart';
import 'package:myemail/domain/account.dart';
import 'package:myemail/domain/calendar_event.dart';
import 'package:myemail/domain/draft.dart';
import 'package:myemail/domain/mail_message.dart';

/// The walk of a Microsoft mailbox's folders: one request for the top level
/// and one for each folder with folders under it.
///
/// Microsoft allows an app four requests at once on a mailbox. On 3.26.4
/// every request it turned away in an hour of Ron's phone was a step of
/// this walk: as the app opened, the tree, the list on screen and each
/// Inbox walked the same mailbox at once, and later a refresh walked beside
/// another. What is guarded here is that a mailbox is walked once at a
/// time, by every ask that can share it, and never by an ask that must see
/// a change the walk under way began before.
void main() {
  late _Mailbox server;
  late DateTime now;

  /// Which folder is the Inbox, as asked today: the walk is all a
  /// listing asks.
  WellKnownFolderStore askedToday() => _KeptToday(now);

  GraphTransport transportFor(_Mailbox mailbox) => GraphTransport(
        accountId: 'acct-1',
        idMap: MemoryGraphIdMap(),
        wellKnownFolders: askedToday(),
        clock: () => now,
        api: GraphMailApi(
          accessToken: ({bool force = false}) async => 'token',
          httpClient: http_testing.MockClient(mailbox.handle),
          sleep: (_) async {},
        ),
      );

  setUp(() {
    now = DateTime(2026, 12, 17, 17, 12);
    server = _Mailbox()
      ..folder('f-inbox', 'Inbox')
      ..folder('f-work', 'Work')
      ..folder('f-inv', 'Invoices', parent: 'f-work');
  });

  /// Lets every request already started reach the server, or finish.
  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  test('asked twice at once, the folders are walked once', () async {
    final t = transportFor(server);
    server.hold();

    final first = t.listFolders();
    final second = t.listFolders();
    await server.walkArrived;
    server.release();

    final paths = [for (final f in await first) f.path];
    expect([for (final f in await second) f.path], paths);
    expect(paths, containsAll(['Inbox', 'Work', 'Work/Invoices']));
    expect(server.walkRequests, 2,
        reason: 'the top level and Work: one walk, not two');
  });

  test('as the app opens, the tree and each folder synced share one walk',
      () async {
    // A new connection knows no folder yet, and each folder's sync looked
    // for its own by walking the mailbox, beside the tree's walk.
    final t = transportFor(server);
    server.hold();

    final tree = t.listFolders();
    final inbox = t.selectFolder('Inbox');
    final invoices = t.selectFolder('Work/Invoices');
    await server.walkArrived;
    await settle();
    server.release();

    await tree;
    await inbox;
    await invoices;
    expect(server.walkRequests, 2);
    expect(server.mostWalking, 1);
  });

  test('an ask after a change waits for the walk begun before it, and '
      'walks again', () async {
    // The refresh after a new folder, or a mark read, is there to show it.
    // Given the walk already under way, it showed the tree from before.
    final t = transportFor(server);
    server.hold();

    final before = t.listFolders();
    await server.walkArrived;
    await t.createFolder('New');
    final after = t.listFolders();
    await settle();
    expect(server.walkRequests, 1,
        reason: 'not a second walk beside the first');
    // Asked while the second waits its turn: it shares that one.
    final alsoAfter = t.listFolders();
    server.release();

    expect([for (final f in await before) f.path], isNot(contains('New')),
        reason: 'begun before the folder was made');
    expect([for (final f in await after) f.path], contains('New'));
    expect([for (final f in await alsoAfter) f.path], contains('New'));
    expect(server.walkRequests, 4, reason: 'two walks of two requests');
    expect(server.mostWalking, 1);
  });

  test('a walk that fails fails every ask that shared it, and the next '
      'ask walks afresh', () async {
    final t = transportFor(server);
    server
      ..hold()
      ..refuseWalk = true;

    final first = t.listFolders();
    final second = t.listFolders();
    await server.walkArrived;
    server.release();

    final firstFails = expectLater(first, throwsA(isA<ConnectionFailed>()));
    final secondFails =
        expectLater(second, throwsA(isA<ConnectionFailed>()));
    await firstFails;
    await secondFails;
    expect(server.walkRequests, 1, reason: 'one walk, shared');

    server.refuseWalk = false;
    final again = await t.listFolders();
    expect([for (final f in again) f.path], contains('Work/Invoices'));
    expect(server.walkRequests, 3);
  });

  test('a folder a listing of moments ago did not have is not walked for '
      'again', () async {
    // Asked by a list on screen or a widget for a folder gone from the
    // server, every ask walked the whole mailbox.
    final t = transportFor(server);
    await t.listFolders();
    expect(server.walkRequests, 2);

    await expectLater(t.selectFolder('Gone'), throwsStateError);
    expect(server.walkRequests, 2, reason: 'listed moments ago');

    // Half a minute on, it may have been made elsewhere: walked.
    now = now.add(GraphTransport.notThereFor);
    await expectLater(t.selectFolder('Gone'), throwsStateError);
    expect(server.walkRequests, 4);

    // And at once after a change made here.
    await t.createFolder('Made here');
    await expectLater(t.selectFolder('Gone'), throwsStateError);
    expect(server.walkRequests, 6);
  });

  test('a change moves the mark; a question, and asking which folder is '
      'the Inbox, do not', () async {
    final api = GraphMailApi(
      accessToken: ({bool force = false}) async => 'token',
      httpClient: http_testing.MockClient(server.handle),
    );
    final start = api.changeMark;

    await api.folder('f-inbox');
    await api.wellKnownFolderIds();
    expect(api.changeMark, start);

    await api.setRead('m-1', true);
    expect(api.changeMark, isNot(start));
  });

  test('a message sent is a change: the listing after it is not one begun '
      'before', () async {
    // A send goes by GraphSender, not through the transport, and puts a
    // copy in Sent Items: the refresh after it is there to count it.
    GraphTransport? graph;
    final engine = CachedImapEngine(
      accountStore: MemoryAccountStore(),
      credentialStore: MemoryCredentialStore(),
      cache: MemoryCacheStore(),
      transportFactory: (_, _) => graph = transportFor(server),
      graphSenderFactory: (_, _) => GraphSender(
        accessToken: ({bool force = false}) async => 'graph-token',
        lookAfter: const [Duration.zero],
        httpClient: http_testing.MockClient((request) async {
          if (request.method == 'POST') return http.Response('', 202);
          return http.Response(jsonEncode({'value': <Object?>[]}), 200);
        }),
      ),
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
    final t = graph!;
    // The engine's own connection, open.
    await engine.loadFolders(account.id);
    expect(identical(graph, t), isFalse,
        reason: 'the probe is closed and another made');
    final open = graph!;
    server
      ..walkRequests = 0
      ..hold();

    final before = open.listFolders();
    await server.walkArrived;
    await engine.sendDraft(Draft(
      accountId: account.id,
      kind: ComposeKind.newMessage,
      to: const [MailAddress(email: 'dana@example.com')],
      subject: 'Thursday',
      htmlBody: '<p>Ten works.</p>',
    ));
    final after = open.listFolders();
    await settle();
    server.release();
    await before;
    await after;

    expect(server.walkRequests, 4, reason: 'walked again after the send');
  });

  test('an ask after a change, waiting on a walk that fails, still walks, '
      'and is answered', () async {
    final t = transportFor(server);
    server
      ..hold()
      ..refuseWalk = true;

    final before = t.listFolders();
    final beforeFails = expectLater(before, throwsA(isA<ConnectionFailed>()));
    await server.walkArrived;
    await t.createFolder('New');
    final after = t.listFolders();
    await settle();
    server
      ..refuseWalk = false
      ..release();

    await beforeFails;
    expect([for (final f in await after) f.path], contains('New'));
  });

  test('each ask gets a list of its own, the one that began the walk too',
      () async {
    final t = transportFor(server);
    server.hold();

    // The first to ask empties its list as soon as it has it, before the
    // second has been handed anything.
    final first = t.listFolders().then((folders) => folders..clear());
    final second = t.listFolders().then((folders) => folders..clear());
    final third = t.listFolders();
    await server.walkArrived;
    server.release();

    await first;
    await second;
    expect(await third, hasLength(3));
  });

  test('a walk begun while a change was on its way does not say a folder '
      'is not there', () async {
    // A mark sent, the walk begun, the mark answered: what the walk found
    // may be from before the mark, so it is not taken as the last word.
    final t = transportFor(server);
    await t.listFolders();
    server.holdPatch();
    final mark = t.api.setRead('m-1', true);
    await server.patchArrived;
    await t.listFolders();
    server.releasePatch();
    await mark;
    final walked = server.walkRequests;

    await expectLater(t.selectFolder('Gone'), throwsStateError);
    expect(server.walkRequests, walked + 2, reason: 'looked for again');
  });

  test('a batch of questions alone is not a change; one with a mark is',
      () async {
    final api = GraphMailApi(
      accessToken: ({bool force = false}) async => 'token',
      httpClient: http_testing.MockClient(server.handle),
    );
    final start = api.changeMark;

    await api.batch(const [
      GraphRequest('GET', '/me/messages/m-1/attachments'),
      GraphRequest('GET', '/me/messages/m-2/attachments'),
    ]);
    expect(api.changeMark, start);

    await api.batch([
      const GraphRequest('GET', '/me/messages/m-1/attachments'),
      GraphRequest.read('m-2', true),
    ]);
    expect(api.changeMark, isNot(start));
  });

  test('closed while an ask waits its turn: no walk on the closed '
      'connection, and the ask fails', () async {
    // The account removed, or signed in again, meanwhile. Walked anyway,
    // it opened a connection never closed, and wrote the removed
    // account's folder list back.
    final t = transportFor(server);
    server.hold();

    final before = t.listFolders();
    await server.walkArrived;
    await t.createFolder('New');
    final after = t.listFolders();
    final afterFails = expectLater(after, throwsA(isA<ConnectionFailed>()));
    await t.close();
    server.release();
    await before;
    await afterFails;

    expect(server.walkRequests, 2, reason: 'the first walk alone');
    await expectLater(t.listFolders(), throwsA(isA<ConnectionFailed>()));
    expect(server.walkRequests, 2);
  });

  test('a change to a calendar is a change to the mailbox', () async {
    // An answer, a change or a cancellation puts mail in Sent Items, and
    // Exchange may take the invitation out of the Inbox, by the calendar's
    // own route rather than the mail connection's.
    GraphTransport? graph;
    final engine = CachedImapEngine(
      accountStore: MemoryAccountStore(),
      credentialStore: MemoryCredentialStore(),
      cache: MemoryCacheStore(),
      transportFactory: (_, _) => graph = transportFor(server),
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
    await engine.loadFolders(account.id);
    final mark = graph!.api.changeMark;

    // Refused before anything is sent (not the organiser's to cancel), so
    // no calendar is reached; the change is said all the same.
    await expectLater(
      engine.cancelEvent(CalendarEvent(
        id: 'e-1',
        accountId: account.id,
        title: 'Thursday',
        start: DateTime(2026, 12, 18, 10),
        end: DateTime(2026, 12, 18, 11),
        organizer: const MailAddress(email: 'dana@example.com'),
      )),
      throwsArgumentError,
    );

    expect(graph!.api.changeMark, isNot(mark));
  });

  test('the change the worker says it made is heard', () async {
    GraphTransport? graph;
    final engine = CachedImapEngine(
      accountStore: MemoryAccountStore(),
      credentialStore: MemoryCredentialStore(),
      cache: MemoryCacheStore(),
      transportFactory: (_, _) => graph = transportFor(server),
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
    await engine.loadFolders(account.id);
    final walked = server.walkRequests;

    // Gone from the listing of a moment ago, but the worker has been
    // filing: looked for again.
    engine.changedElsewhere();
    await expectLater(graph!.selectFolder('Gone'), throwsStateError);
    expect(server.walkRequests, walked + 2);
  });

  test('the log names a request without its ids or mailbox', () {
    expect(
      graphPathForLog(Uri.parse('https://graph.microsoft.com/v1.0/me/'
          'mailFolders/AAMkAGI2THVSAAA%3D/childFolders?%24top=100')),
      '/v1.0/me/mailFolders/{id}/childFolders',
    );
    expect(
      graphPathForLog(Uri.parse('https://graph.microsoft.com/v1.0/users/'
          'shared%40hadco.example/messages/AQMkADAw-1/\$value')),
      '/v1.0/users/{id}/messages/{id}/\$value',
    );
    expect(
      graphPathForLog(Uri.parse('https://graph.microsoft.com/v1.0/me/'
          'events/AAMkAD1=/microsoft.graph.cancel')),
      '/v1.0/me/events/{id}/microsoft.graph.cancel',
    );
    expect(graphPathForLog(Uri.parse('https://graph.microsoft.com/v1.0/\$batch')),
        '/v1.0/\$batch');
  });

  test('a throttle waited out is said without ids, the calendar\'s too',
      () async {
    // The next phone log is to show whether calendar requests are part of
    // a burst, without a folder's, a message's or an event's id in it.
    final said = <String>[];
    final saying = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) => said.add('$message');
    addTearDown(() => debugPrint = saying);
    var throttled = false;
    http.Response answer(http.Request request) {
      if (!throttled) {
        throttled = true;
        return http.Response('{}', 429, headers: const {'retry-after': '3'});
      }
      return request.method == 'DELETE'
          ? http.Response('', 204)
          : http.Response(jsonEncode(server.folders['f-inbox']), 200);
    }

    await GraphMailApi(
      accessToken: ({bool force = false}) async => 'token',
      httpClient: http_testing.MockClient((r) async => answer(r)),
      sleep: (_) async {},
    ).folder('AAMkInbox1=');
    throttled = false;
    await GraphCalendarApi(
      accessToken: ({bool force = false}) async => 'token',
      httpClient: http_testing.MockClient((r) async => answer(r)),
      sleep: (_) async {},
    ).deleteEvent('AAMkEvent2=');

    expect(said, contains('[myemail] Microsoft asked for 3s before trying '
        'again: GET /v1.0/me/mailFolders/{id}'));
    expect(said, contains('[myemail] calendar: Microsoft asked for 3s '
        'before trying again: DELETE /v1.0/me/events/{id}'));
    expect(said.join(), isNot(contains('AAMk')));
  });
}

/// One Microsoft mailbox, answering the walk, a folder asked for by id,
/// a folder made, a mark, and the question of which folder is the Inbox.
class _Mailbox {
  final Map<String, Map<String, Object?>> folders = {};

  /// Every request of a walk: the top level, and the folders under one.
  int walkRequests = 0;

  /// The most walk requests with this server at once.
  int mostWalking = 0;
  int _walking = 0;

  /// Answer every walk request with a refusal.
  bool refuseWalk = false;

  Completer<void>? _held;
  Completer<void> _arrived = Completer<void>();
  Completer<void>? _patchHeld;
  final Completer<void> _patchArrived = Completer<void>();

  /// Hold the next PATCH until [releasePatch].
  void holdPatch() => _patchHeld = Completer<void>();

  void releasePatch() {
    _patchHeld?.complete();
    _patchHeld = null;
  }

  /// A PATCH has come in since [holdPatch].
  Future<void> get patchArrived => _patchArrived.future;

  /// Hold walk requests until [release], each answered with the folders as
  /// they were when it came in.
  void hold() {
    _held = Completer<void>();
    _arrived = Completer<void>();
  }

  void release() {
    _held?.complete();
    _held = null;
  }

  /// A walk request has come in since [hold].
  Future<void> get walkArrived => _arrived.future;

  void folder(String id, String name, {String? parent}) {
    folders[id] = {
      'id': id,
      'displayName': name,
      'parentFolderId': ?parent,
      'childFolderCount': 0,
      'totalItemCount': 0,
      'unreadItemCount': 0,
    };
    if (parent != null) {
      final above = folders[parent]!;
      above['childFolderCount'] = (above['childFolderCount'] as int) + 1;
    }
  }

  static http.Response _json(Object? body) => http.Response(
        jsonEncode(body),
        200,
        headers: const {'content-type': 'application/json'},
      );

  Future<http.Response> handle(http.Request request) async {
    final path = Uri.decodeComponent(request.url.path);
    final top = path.endsWith('/me/mailFolders');
    if (request.method == 'GET' && (top || path.endsWith('/childFolders'))) {
      walkRequests++;
      _walking++;
      if (_walking > mostWalking) mostWalking = _walking;
      try {
        final parent = top ? null : path.split('/').reversed.elementAt(1);
        final answer = refuseWalk
            ? http.Response(
                jsonEncode({
                  'error': {'code': 'BadRequest'},
                }),
                400,
                headers: const {'content-type': 'application/json'},
              )
            : _json({
                'value': [
                  for (final f in folders.values)
                    if (f['parentFolderId'] == parent) Map.of(f),
                ],
              });
        final held = _held;
        if (held != null) {
          if (!_arrived.isCompleted) _arrived.complete();
          await held.future;
        }
        return answer;
      } finally {
        _walking--;
      }
    }
    if (request.method == 'GET' && path.contains('/me/mailFolders/')) {
      final folder = folders[path.split('/').last];
      return folder == null ? http.Response('{}', 404) : _json(folder);
    }
    if (request.method == 'POST' && top) {
      final name = (jsonDecode(request.body) as Map)['displayName'] as String;
      final id = 'f-new-${folders.length}';
      folder(id, name);
      return _json(folders[id]);
    }
    if (request.method == 'POST' && path.endsWith(r'/$batch')) {
      final asked = (jsonDecode(request.body) as Map)['requests'] as List;
      return _json({
        'responses': [
          for (final r in asked.cast<Map>())
            {
              'id': r['id'],
              'status': 200,
              'body': {'id': 'f-${r['id']}'},
            },
        ],
      });
    }
    if (request.method == 'PATCH') {
      final held = _patchHeld;
      if (held != null) {
        if (!_patchArrived.isCompleted) _patchArrived.complete();
        await held.future;
      }
      return _json({});
    }
    return http.Response('{}', 404);
  }
}

/// Which folder is the Inbox, as asked at [at].
class _KeptToday implements WellKnownFolderStore {
  _KeptToday(this.at);

  final DateTime at;

  @override
  WellKnownFolders? read(String accountId) =>
      WellKnownFolders(const {'inbox': 'f-inbox'}, at);

  @override
  Future<void> write(String accountId, WellKnownFolders known) async {}

  @override
  Future<void> delete(String accountId) async {}
}

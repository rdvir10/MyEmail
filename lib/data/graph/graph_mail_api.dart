import 'dart:async';
import 'dart:collection' show Queue;
import 'dart:convert';

import '../../domain/calendar_invite.dart';
import '../../domain/draft.dart' show SendFailed;
import '../../domain/importance.dart';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'package:http/http.dart' as http;

import '../answer_limit.dart';
import '../auth/microsoft_oauth.dart' show SignInUnreachable;
import '../compose/mime_parts.dart' show bareContentId;
import '../imap/imap_mapping.dart' show htmlToText;
import '../mail_engine.dart';
import 'graph_log_path.dart';

/// A thin, typed client over the Microsoft Graph mail endpoints.
///
/// Knows about HTTP, JSON and Graph's shapes, and nothing about this app's
/// domain: the mapping to folders and messages lives in GraphTransport, so
/// this can be read against Microsoft's reference page and checked line by
/// line without also holding the app's model in mind.
///
/// Every call takes its access token from [accessToken] rather than holding
/// one. Graph tokens last about an hour and a sync can outlive that.
class GraphMailApi {
  GraphMailApi({
    required this.accessToken,
    http.Client? httpClient,
    this.sleep,
    this.mailbox,
  }) : _given = httpClient;

  final Future<String> Function({bool force}) accessToken;

  /// A shared mailbox's address, for one reached through another account's
  /// sign-in; null for the signed-in account's own (`/me`).
  final String? mailbox;

  /// Whose mailbox the paths name: `me`, or `users/<address>`.
  String get _me =>
      mailbox == null ? 'me' : 'users/${Uri.encodeComponent(mailbox!)}';

  /// A [GraphRequest]'s path, which names `/me`, for this mailbox.
  String _at(String path) =>
      mailbox != null && path.startsWith('/me/')
          ? '/$_me/${path.substring(4)}'
          : path;

  /// A client handed in, which belongs to whoever handed it in.
  final http.Client? _given;

  /// One made here, kept, and closed by [close].
  ///
  /// Held rather than made per request because every request to Graph is a
  /// fresh TLS handshake otherwise, and opening a folder on a work mailbox
  /// is a dozen requests. Reusing the connection takes the largest single
  /// constant off the time before mail appears.
  http.Client? _own;

  http.Client get _client => _given ?? (_own ??= http.Client());

  /// Overridden by tests, which must not really wait out a throttle.
  final Future<void> Function(Duration)? sleep;

  /// How many times a throttled request is tried again before giving up.
  ///
  /// Graph throttles per app and per mailbox, and it throttles bursts hardest
  /// — which is exactly what adding an account is. It says how long to wait in
  /// a Retry-After header, so the right thing is to wait and try again rather
  /// than hand somebody a message about rate limiting that they can do nothing
  /// with except tap the button again themselves.
  static const maxThrottleRetries = 3;

  /// Longer than this and waiting is worse than reporting. Graph occasionally
  /// asks for minutes, and an app that appears frozen for three of them is
  /// not obviously better than one that says what happened.
  static const maxThrottleWait = Duration(seconds: 30);

  /// How many requests are with Microsoft at once; the rest wait their
  /// turn here.
  ///
  /// Microsoft allows an app four at a time on one mailbox and answers the
  /// fifth with a 429, which is then waited out for seconds. Opening one
  /// message could send a dozen together: a request for each picture in
  /// it, beside the body, the files, the mark as read and whatever sync was
  /// under way. Some were turned away, and the pictures, or the next
  /// message opened, came seconds late. Three, which leaves one for the
  /// background sync: it runs in an isolate of its own and counts against
  /// the same four.
  ///
  /// A `$batch` counts as one here, but Microsoft runs an unordered one's
  /// requests up to four at a time on the mailbox, so on its own it can
  /// fill the four: [batch]'s moves, marks and deletes can. Chained with
  /// dependsOn it is one at a time, as [wellKnownFolderIds] always is.
  static const maxAtOnce = 3;

  int _atOnce = 0;
  final Queue<Completer<void>> _waiting = Queue();

  /// [send] when fewer than [maxAtOnce] requests are out, first come first
  /// served.
  Future<T> _inTurn<T>(Future<T> Function() send) async {
    if (_atOnce < maxAtOnce) {
      _atOnce++;
    } else {
      final turn = Completer<void>();
      _waiting.add(turn);
      // Handed the place of the request that finished, so the count stays.
      await turn.future;
    }
    try {
      return await send();
    } finally {
      if (_waiting.isEmpty) {
        _atOnce--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  /// Moved on as each change to the mailbox is sent through this object,
  /// and again as it is answered: a move, a mark, a delete, a folder made
  /// or renamed, a draft saved. Also by [changedElsewhere].
  ///
  /// For GraphTransport, which shares a folder listing under way with a
  /// second ask only where this has not moved since the listing began: one
  /// begun before a message was marked read has the unread count from
  /// before, and handed to the refresh that followed the mark, it put the
  /// old count back in the tree.
  int get changeMark => _changeMark;
  int _changeMark = 0;

  /// A change to the mailbox made other than through this object: a
  /// message sent, which goes by GraphSender. Said as it starts and as it
  /// ends; see [changeMark].
  void changedElsewhere() => _changeMark++;

  /// Said in the log, with [what] was asked: waited out in silence, a
  /// throttle looked like nothing but a slow app.
  Future<void> _waitOut(Duration wait, String what) {
    debugPrint('[myemail] Microsoft asked for ${wait.inSeconds}s before '
        'trying again: $what');
    return (sleep ?? _realSleep)(wait);
  }

  static const base = 'https://graph.microsoft.com/v1.0';

  /// Every property of a mail folder that v1.0 actually has.
  ///
  /// Deliberately not `wellKnownName`, which exists only in the beta API.
  /// Asking for it here made Graph refuse the whole request with a bare
  /// BadRequest, so every folder listing failed and nothing loaded at all.
  /// See [wellKnownFolderIds] for how the special folders are found instead.
  static const folderFields =
      'id,displayName,parentFolderId,childFolderCount,totalItemCount,'
      'unreadItemCount';

  /// The folders Outlook makes for everyone, by the names Graph answers to.
  ///
  /// These are addressable in place of an id — `/me/mailFolders/inbox` works
  /// whatever the mailbox language — which is what makes it possible to learn
  /// which folder is which without the beta-only property.
  static const wellKnownNames = [
    'inbox',
    'drafts',
    'sentitems',
    'deleteditems',
    'junkemail',
    'archive',
  ];

  /// The ones every Exchange mailbox has: all but Archive. See
  /// [wellKnownFolderIds].
  static const alwaysThere = {
    'inbox',
    'drafts',
    'sentitems',
    'deleteditems',
    'junkemail',
  };

  /// What a message list needs. Asking for everything would pull each body
  /// down with its list row, which is the difference between a folder opening
  /// at once and it opening after a megabyte.
  static const headerFields =
      'id,subject,from,toRecipients,ccRecipients,replyTo,receivedDateTime,'
      'isRead,flag,hasAttachments,bodyPreview,internetMessageId,'
      'conversationId,importance';

  /// What was last done to a message, as Exchange keeps it: the MAPI
  /// properties PidLastVerbExecuted and PidLastVerbExecutionTime. Graph has
  /// no property of its own for either, so they are read and written by
  /// their tags.
  static const lastVerbProperty = 'Integer 0x1081';
  static const lastVerbTimeProperty = 'SystemTime 0x1082';

  /// PidTagIconIndex: the icon Outlook draws beside a message in its own
  /// list, replied (261) or forwarded (262). Outlook on a desktop draws its
  /// arrow from this, not from the last verb, so without it a reply sent
  /// here went unmarked there.
  static const iconIndexProperty = 'Integer 0x1080';

  /// PidTagMessageSize: the size of the whole message, files and all, as
  /// Outlook shows it in its Size column. Graph has no property of its own
  /// for it, and a list row carries no size otherwise, so the paperclip on a
  /// Microsoft row stood alone where Gmail's said what it weighed.
  static const messageSizeProperty = 'Integer 0x0E08';

  /// The last verb's values for a reply, a reply to all and a forward.
  /// Other values stand for other things done to a message, and are neither.
  static const verbReply = 102;
  static const verbReplyAll = 103;
  static const verbForward = 104;

  /// The last verb and the icon, asked for with every list row in the same
  /// request as the row. Asked for separately it would be a request per
  /// message. Both, because Outlook on a desktop draws its arrow from the
  /// icon and a forward made there left the last verb unset on the server,
  /// so the arrow shown there was not shown here.
  static const lastVerbExpand =
      "singleValueExtendedProperties(\$filter=id eq '$lastVerbProperty' "
      "or id eq '$iconIndexProperty' or id eq '$messageSizeProperty')";

  /// The icon's values for a reply and a forward; see [iconIndexProperty].
  static const iconReplied = 261;
  static const iconForwarded = 262;

  /// An extended property's id as its type and tag number, or the id in
  /// lower case where it is not in that form.
  @visibleForTesting
  static String propertyKey(String id) {
    final trimmed = id.trim();
    final space = trimmed.lastIndexOf(' ');
    if (space > 0) {
      final tag = trimmed.substring(space + 1).toLowerCase();
      if (tag.startsWith('0x')) {
        final number = int.tryParse(tag.substring(2), radix: 16);
        if (number != null) {
          return '${trimmed.substring(0, space).toLowerCase()} $number';
        }
      }
    }
    return trimmed.toLowerCase();
  }

  // --- folders ---------------------------------------------------------------

  /// Every folder, including nested ones.
  ///
  /// Graph returns only the top level from /me/mailFolders, so this walks
  /// down. [maxDepth] stops a malformed parent chain from recursing forever;
  /// real mailboxes are nowhere near it. [onRequest] is told of each
  /// request the walk makes, for the log.
  Future<List<GraphFolder>> listFolders({
    int maxDepth = 8,
    void Function()? onRequest,
  }) async {
    final folders = <GraphFolder>[];

    Future<void> walk(String? parentId, int depth) async {
      if (depth > maxDepth) return;
      final path = parentId == null
          ? '/$_me/mailFolders'
          : '/$_me/mailFolders/${_id(parentId)}/childFolders';
      var next = Uri.parse('$base$path').replace(queryParameters: {
        '\$top': '100',
        '\$select': folderFields,
      });

      while (true) {
        onRequest?.call();
        final json = await _get(next);
        final values = json['value'];
        if (values is! List) break;
        for (final entry in values) {
          if (entry is! Map) continue;
          final folder = GraphFolder.fromJson(entry.cast<String, Object?>());
          if (folder == null) continue;
          folders.add(folder);
          if (folder.childFolderCount > 0) {
            await walk(folder.id, depth + 1);
          }
        }
        // Graph pages with an opaque link rather than a skip count; following
        // it is the only supported way to get the rest.
        final link = json['@odata.nextLink'];
        if (link is! String) break;
        next = Uri.parse(link);
      }
    }

    await walk(null, 0);
    return folders;
  }

  Future<GraphFolder> folder(String folderId) async {
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/${_id(folderId)}').replace(
        queryParameters: {r'$select': folderFields},
      ),
    );
    final folder = GraphFolder.fromJson(json);
    if (folder == null) {
      throw const ConnectionFailed('Microsoft sent back an unreadable folder.');
    }
    return folder;
  }

  /// Which folder id is the Inbox, the Sent folder, and so on.
  ///
  /// One request per name, sent together in one `$batch`. That is the
  /// supported way: v1.0 has no property saying what a folder is for, but
  /// it will resolve these names to the right folder in any mailbox, in any
  /// language. GraphTransport keeps the answer, and asks this rarely.
  ///
  /// Every name is answered or this throws. A name Microsoft said it has
  /// no folder for, or would not show (a 404, a 403), simply does not
  /// appear: that is an answer. Archive is the common case — plenty of
  /// mailboxes have never had one — and a shared mailbox may not let a
  /// delegate see its Inbox. A name that was throttled, met a fault or was
  /// left out of the reply is no answer, and is asked again.
  ///
  /// So, at first, is a refusal of any of [alwaysThere] on the account's
  /// own mailbox, which has every one of them. Taken for an answer, one
  /// refused by a passing fault was kept for a day: with no Deleted Items,
  /// every delete was for good, with no Undo; with no Inbox, no
  /// notifications. It is asked once more. Refused again, it is left out
  /// and the answer is marked not [WellKnownAnswer.whole]: some mailboxes
  /// never had all of them made, and throwing there failed every listing,
  /// as nothing was ever kept to fall back on.
  ///
  /// Throttled with [waitIfBusy] false, this throws at once rather than
  /// waiting it out, the batch itself included, and a refusal is not asked
  /// again: for a caller that has an answer from before to use.
  Future<WellKnownAnswer> wellKnownFolderIds({
    bool waitIfBusy = true,
  }) async {
    final found = <String, String>{};
    var whole = true;
    var askedAgainForRefusal = false;
    var asking = wellKnownNames;
    for (var throttled = 0;;) {
      // One request, not one per name. Six at once was a burst, and a burst
      // is what Graph throttles hardest — adding an account could fail
      // outright with a 429 before anything had loaded.
      //
      // And each after the one before (dependsOn), not side by side.
      // Microsoft allows an app four requests at once on one mailbox, and
      // runs the requests of an unordered batch four at a time: the batch
      // alone filled the mailbox, and the folder walk started beside it, or
      // anything else under way, made a fifth, which was turned away. This
      // was the request Microsoft throttled most. In a chain the batch is
      // one request on the mailbox at a time.
      final json = await _post(
        Uri.parse('$base/\$batch'),
        {
          'requests': [
            for (final (i, name) in asking.indexed)
              {
                'id': name,
                if (i > 0) 'dependsOn': [asking[i - 1]],
                'method': 'GET',
                'url': '/$_me/mailFolders/$name?\$select=id',
              },
          ],
        },
        waitIfBusy: waitIfBusy,
        // Only GETs inside: it changes nothing.
        reads: true,
      );

      // A batch answers 200 even when the requests inside it did not, so
      // each one carries its own status. A 429 or a 5xx is no answer at
      // all: Graph throttles the requests inside a batch one by one. Read
      // as "no such folder", a throttled Inbox was listed as an ordinary
      // folder, and the account went without notifications, the unified
      // Inbox and Undo until a later listing happened to get through.
      //
      // A 424 is no answer either: in a chain, everything after a request
      // that failed fails with it, unasked. Archive goes last, being the
      // one most often missing, so its 404 fails nothing.
      final responses = json['responses'];
      final byName = {
        for (final entry in responses is List ? responses : const [])
          if (entry is Map && entry['id'] is String)
            entry['id'] as String: entry,
      };
      final busyNames = <String>[];
      final refusedHere = <String>[];
      final unasked = <String>[];
      var refused = false;
      var wait = Duration.zero;
      for (final name in asking) {
        final entry = byName[name];
        final status = entry?['status'];
        if (status == 200) {
          final body = entry!['body'];
          final id = body is Map ? body['id'] : null;
          if (id is String && id.isNotEmpty) found[name] = id;
        } else if (status == 424) {
          unasked.add(name);
        } else if (status is! int ||
            status == 429 ||
            status >= 500 ||
            (mailbox == null && alwaysThere.contains(name))) {
          busyNames.add(name);
          if (status is int && status < 500 && status != 429) {
            refusedHere.add(name);
          }
          final asked = _innerRetryAfter(entry?['headers']);
          if (asked > wait) wait = asked;
        } else {
          refused = true;
        }
      }
      if (busyNames.isEmpty && unasked.isEmpty) {
        return (ids: found, whole: whole);
      }
      // Nothing busy but the own mailbox refusing, and it has been asked
      // again (or is not to be): left out, and what was behind it asked.
      // Once, not three times: a passing fault is caught by asking once
      // more, and a mailbox that always refuses one would otherwise sit
      // through three waits at every listing.
      if (busyNames.isNotEmpty &&
          refusedHere.length == busyNames.length &&
          (!waitIfBusy ||
              askedAgainForRefusal ||
              throttled >= maxThrottleRetries ||
              wait > maxThrottleWait)) {
        whole = false;
        if (unasked.isEmpty) return (ids: found, whole: whole);
        asking = unasked;
        continue;
      }
      if (busyNames.isNotEmpty) {
        if (!waitIfBusy ||
            throttled >= maxThrottleRetries ||
            wait > maxThrottleWait) {
          // Busy, which passes: not a refusal. A change kept for later is
          // tried again for this, not given up on.
          throw const GraphUnavailable(
            'Microsoft is busy and would not say which folder is the Inbox. '
            'Try again shortly.',
          );
        }
        throttled++;
        if (refusedHere.length == busyNames.length) {
          askedAgainForRefusal = true;
        }
        await _waitOut(wait, 'which folders are the Inbox and the rest');
        // With what was left unasked behind it, in a chain again.
        asking = [
          for (final name in asking)
            if (busyNames.contains(name) || unasked.contains(name)) name,
        ];
      } else if (refused) {
        // Left unasked behind a folder that is not there or not to be
        // seen: those, in a chain again. Unchained they were five at once
        // beside the walk, the burst this chain is here to avoid. Each
        // round answers at least its first, so it ends; and the answer is
        // kept, so it is not every listing.
        asking = unasked;
      } else {
        // Failed behind nothing that failed. The first of a chain depends
        // on nothing, so this is Microsoft not keeping to its own rules,
        // and asking the same again would go round for ever.
        throw const GraphUnavailable(
          'Microsoft would not say which folder is the Inbox. '
          'Try again shortly.',
        );
      }
    }
  }

  /// How long one request inside a batch asked to be left, 2 s if it did
  /// not say.
  static Duration _innerRetryAfter(Object? headers) {
    if (headers is Map) {
      for (final MapEntry(:key, :value) in headers.entries) {
        if ('$key'.toLowerCase() != 'retry-after') continue;
        final seconds = int.tryParse('$value'.trim());
        if (seconds != null) return Duration(seconds: seconds);
      }
    }
    return const Duration(seconds: 2);
  }

  Future<GraphFolder> createFolder({
    required String displayName,
    String? parentId,
  }) async {
    final path = parentId == null
        ? '/$_me/mailFolders'
        : '/$_me/mailFolders/${_id(parentId)}/childFolders';
    final json = await _post(
      Uri.parse('$base$path'),
      {'displayName': displayName},
    );
    final folder = GraphFolder.fromJson(json);
    if (folder == null) {
      throw const ConnectionFailed('Microsoft created the folder but sent '
          'back something unreadable.');
    }
    return folder;
  }

  Future<void> renameFolder(String folderId, String displayName) => _patch(
        Uri.parse('$base/$_me/mailFolders/${_id(folderId)}'),
        {'displayName': displayName},
      );

  /// Reparent, which Graph does as a move rather than as a rename.
  Future<void> moveFolder(String folderId, String newParentId) => _post(
        Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/move'),
        {'destinationId': newParentId},
      );

  Future<void> deleteFolder(String folderId) =>
      _delete(Uri.parse('$base/$_me/mailFolders/${_id(folderId)}'));

  // --- messages --------------------------------------------------------------

  /// A page of a folder's messages, newest first.
  Future<List<GraphMessage>> messages(
    String folderId, {
    int skip = 0,
    int top = 50,
    DateTime? receivedAfter,
  }) async {
    final query = {
      '\$select': headerFields,
      '\$expand': lastVerbExpand,
      '\$orderby': 'receivedDateTime desc',
      '\$top': '$top',
      if (skip > 0) '\$skip': '$skip',
      if (receivedAfter != null)
        '\$filter': 'receivedDateTime ge '
            '${receivedAfter.toUtc().toIso8601String()}',
    };
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages')
          .replace(queryParameters: query),
    );
    return _messagesFrom(json);
  }

  /// Up to [top] of a folder's unread messages, in whatever order Graph
  /// keeps them, with nothing but their ids: the next to mark read.
  ///
  /// No `$orderby`. Beside a `$filter` on another property Graph can
  /// refuse the request as an inefficient filter, and the order does not
  /// matter to mail that is about to be read.
  Future<List<GraphMessage>> unreadMessages(
    String folderId, {
    int top = 100,
  }) async {
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages').replace(
        queryParameters: {
          '\$filter': 'isRead eq false',
          '\$select': 'id,isRead',
          '\$top': '$top',
        },
      ),
    );
    return _messagesFrom(json);
  }

  /// One message's headers, or null if it is no longer there.
  ///
  /// Null rather than an error: a message deleted from another device is the
  /// ordinary case, not a failure, and the sync mirrors the deletion.
  Future<GraphMessage?> message(String messageId) async {
    try {
      final json = await _get(
        Uri.parse('$base/$_me/messages/${_id(messageId)}').replace(
          queryParameters: {
            '\$select': headerFields,
            '\$expand': lastVerbExpand,
          },
        ),
      );
      return GraphMessage.fromJson(json);
    } on GraphNotFound {
      return null;
    }
  }

  /// A message's place in its conversation, as base64: what a reply's
  /// `Thread-Index` is made from (see `replyThreadIndex`). Null for a
  /// message that is gone or has none.
  Future<String?> conversationIndex(String messageId) async {
    try {
      final json = await _get(
        Uri.parse('$base/$_me/messages/${_id(messageId)}').replace(
          queryParameters: {'\$select': 'conversationIndex'},
        ),
      );
      final index = json['conversationIndex'];
      return index is String && index.isNotEmpty ? index : null;
    } on GraphNotFound {
      return null;
    }
  }

  /// Whether Graph's [json] for a message says it is meeting mail: typed
  /// as an event message, or carrying the meeting message type only one
  /// has.
  ///
  /// The type is `eventMessage` for a cancellation, `eventMessageRequest`
  /// for an invitation and `eventMessageResponse` for an answer or a new
  /// time proposed. Read as ending in `.eventMessage`, only cancellations
  /// were meetings by their type.
  static bool isMeetingMessage(Map<String, Object?> json) =>
      '${json['@odata.type']}'.startsWith('#microsoft.graph.eventMessage') ||
      json['meetingMessageType'] != null;

  /// The body, in both forms the reading pane can show.
  ///
  /// Two ways of telling a meeting request from a message, because one is
  /// not enough: `@odata.type`, which Graph sends for a derived type but
  /// has been seen left out of a `$select`ed response, and
  /// `meetingMessageType`, asked for through the cast that names it. A
  /// mailbox that refuses the cast falls back to the plain question rather
  /// than failing to show the message at all.
  ///
  /// Only a refusal is asked again plainly. A request that failed for a
  /// moment, throttled or a server fault, is not a mailbox refusing the
  /// cast, and asked again without it the answer can lose the type: the
  /// invitation was then never fetched, and the message was cached as one
  /// without it.
  Future<GraphBody?> body(String messageId) async {
    final uri = Uri.parse('$base/$_me/messages/${_id(messageId)}');
    try {
      final cast = await _exchange(http.Request(
        'GET',
        uri.replace(queryParameters: {
          '\$select': 'body,uniqueBody,hasAttachments,'
              'microsoft.graph.eventMessage/meetingMessageType',
        }),
      ));
      // Refused as a mailbox that does not know the cast refuses it: a 4xx
      // other than one saying the message is gone or asking for a wait, or
      // the 501 Graph gives for something it does not do.
      final status = cast.statusCode;
      final refused = status == 501 ||
          (status >= 400 && status < 500 && status != 404 && status != 429);
      final json = refused
          ? await _get(uri.replace(
              queryParameters: {'\$select': 'body,uniqueBody,hasAttachments'},
            ))
          : _json(cast);
      final body = json['body'];
      if (body is! Map) return null;
      final contentType = '${body['contentType']}'.toLowerCase();
      final content = '${body['content']}';
      return GraphBody(
        html: contentType == 'html' ? content : null,
        text: contentType == 'html' ? null : content,
        hasAttachments: json['hasAttachments'] == true,
        isEventMessage: isMeetingMessage(json),
      );
    } on GraphNotFound {
      return null;
    }
  }

  /// What is attached to a message, without the bytes.
  ///
  /// `$select` matters here: without it Graph returns `contentBytes` for
  /// every attachment, so listing what is on a message downloads all of it.
  Future<List<GraphAttachment>> attachments(String messageId) async {
    final json = await _get(
      Uri.parse('$base/$_me/messages/${_id(messageId)}/attachments').replace(
        queryParameters: {
          '\$select': 'id,name,contentType,size,isInline',
        },
      ),
    );
    return _attachmentsFrom(json);
  }

  static List<GraphAttachment> _attachmentsFrom(Map<String, Object?> json) {
    final value = json['value'];
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is Map<String, Object?>)
          GraphAttachment(
            id: '${item['id']}',
            name: '${item['name'] ?? ''}',
            mimeType: '${item['contentType'] ?? 'application/octet-stream'}',
            sizeBytes: item['size'] is int ? item['size'] as int : 0,
            isInline: item['isInline'] == true,
            // Always on an item of this collection: the base type has
            // subtypes, and Graph names which one each item is.
            isItem: item['@odata.type'] == '#microsoft.graph.itemAttachment',
          ),
    ];
  }

  /// A message's internet headers, as it arrived, in order. Empty for one
  /// made in the mailbox, a draft say, which has none.
  Future<List<({String name, String value})>> internetHeaders(
    String messageId,
  ) async {
    final json = await _get(
      Uri.parse('$base/$_me/messages/${_id(messageId)}').replace(
        queryParameters: {'\$select': 'internetMessageHeaders'},
      ),
    );
    final headers = json['internetMessageHeaders'];
    if (headers is! List) return const [];
    return [
      for (final h in headers)
        if (h is Map && h['name'] is String)
          (name: h['name'] as String, value: '${h['value'] ?? ''}'),
    ];
  }

  // --- recover deleted items -------------------------------------------------

  /// The hidden folder Exchange keeps mail in once it is emptied out of
  /// Deleted Items, or deleted with Shift+Delete in Outlook: what Recover
  /// Deleted Items lists. Reached with the mail permission the app already
  /// has.
  static const recoverableFolder = 'recoverableitemsdeletions';

  /// PidTagDeletedOn: when a message left Deleted Items.
  static const deletedOnProperty = 'SystemTime 0x668F';

  /// Mail in [recoverableFolder], newest received first, [top] from
  /// [skip]; with a [query], what Graph's search finds there instead, in
  /// its own order and not paged, since a search takes no offset.
  Future<List<({GraphMessage message, DateTime? deletedOn})>> recoverable({
    int skip = 0,
    int top = 50,
    String query = '',
  }) async {
    final search = query.trim().replaceAll('"', '');
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/$recoverableFolder/messages').replace(
        queryParameters: {
          '\$select':
              'id,subject,from,receivedDateTime,hasAttachments,bodyPreview',
          '\$expand': "singleValueExtendedProperties(\$filter=id eq "
              "'$deletedOnProperty')",
          '\$top': '$top',
          if (search.isEmpty) '\$orderby': 'receivedDateTime desc',
          if (search.isEmpty && skip > 0) '\$skip': '$skip',
          if (search.isNotEmpty) '\$search': '"$search"',
        },
      ),
    );
    final values = json['value'];
    if (values is! List) return const [];
    return [
      for (final entry in values)
        if (entry is Map)
          if (GraphMessage.fromJson(entry.cast<String, Object?>())
              case final message?)
            (
              message: message,
              deletedOn: _dateProperty(
                entry['singleValueExtendedProperties'],
                deletedOnProperty,
              ),
            ),
    ];
  }

  /// Put [messageIds] from [recoverableFolder] back in the Inbox, twenty
  /// to a request, as Outlook on the web puts back mail whose folder it
  /// cannot tell. Answers the ids that went.
  Future<List<String>> recover(List<String> messageIds) async {
    if (messageIds.isEmpty) return const [];
    final answers = await batch([
      for (final id in messageIds) GraphRequest.move(id, 'inbox'),
    ]);
    return [
      for (final (i, answer) in answers.indexed)
        if (answer.failure == null) messageIds[i],
    ];
  }

  static DateTime? _dateProperty(Object? properties, String wanted) {
    if (properties is! List) return null;
    final key = propertyKey(wanted);
    for (final p in properties) {
      if (p is! Map || propertyKey('${p['id']}') != key) continue;
      return DateTime.tryParse('${p['value']}'.trim())?.toLocal();
    }
    return null;
  }

  /// How important each of [messageIds] is, twenty to a request. A message
  /// that could not be asked about is left out.
  Future<Map<String, Importance>> importanceOf(List<String> messageIds) async {
    if (messageIds.isEmpty) return const {};
    final answers = await batch([
      for (final id in messageIds)
        GraphRequest('GET', '/me/messages/${_id(id)}?\$select=importance'),
    ]);
    return {
      for (final (i, answer) in answers.indexed)
        if (answer.failure == null)
          messageIds[i]: Importance.fromGraph(answer.json['importance']),
    };
  }

  /// What is attached to each of [messageIds], twenty messages to a
  /// request: the names a list row shows under its message. A message
  /// that could not be asked about, gone or refused, is left out.
  Future<Map<String, List<GraphAttachment>>> attachmentsOf(
    List<String> messageIds,
  ) async {
    if (messageIds.isEmpty) return const {};
    final answers = await batch([
      for (final id in messageIds) GraphRequest.attachments(id),
    ]);
    return {
      for (final (i, answer) in answers.indexed)
        if (answer.failure == null)
          messageIds[i]: _attachmentsFrom(answer.json),
    };
  }

  /// The name the message's HTML gives one attachment in a `cid:` link, or
  /// null if it has none or will not say.
  ///
  /// One at a time, and cast to a file in the path: `contentId` is not on
  /// the base attachment type, so the listing cannot select it, and listing
  /// without a selection downloads every file on the message.
  ///
  /// Where the cast is refused, the attachment is asked for whole, which
  /// says the same, bytes and all. For the small pictures a body names that
  /// costs little, and it is not done past [wholeAttachmentLimit]: a
  /// photograph is not worth its own weight again to learn its name. A cast
  /// that answers without a name is believed, and nothing more is asked.
  Future<String?> contentIdOf(
    String messageId,
    String attachmentId, {
    int sizeBytes = 0,
  }) async {
    final at = '$base/$_me/messages/${_id(messageId)}'
        '/attachments/${Uri.encodeComponent(attachmentId)}';
    try {
      final json = await _get(
        Uri.parse('$at/microsoft.graph.fileAttachment')
            .replace(queryParameters: {'\$select': 'id,contentId'}),
      );
      final id = json['contentId'];
      return id is String && id.trim().isNotEmpty ? bareContentId(id) : null;
    } catch (e) {
      // Said, because a picture that never showed failed silently here for
      // as long as it did.
      debugPrint('[myemail] content id: the cast was refused: $e');
    }
    if (sizeBytes > wholeAttachmentLimit) return null;
    try {
      final json = await _get(Uri.parse(at));
      final id = json['contentId'];
      return id is String && id.trim().isNotEmpty ? bareContentId(id) : null;
    } catch (e) {
      // A picture shown as a chip rather than in the body; nothing worse.
      debugPrint('[myemail] content id not had: $e');
      return null;
    }
  }

  /// The largest attachment asked for whole just to learn its Content-ID.
  static const wholeAttachmentLimit = 1024 * 1024;

  /// The event a meeting message links to, or null where it links to none
  /// or the mailbox will not say: the meeting as the calendar has it, which
  /// for one meeting of a series is that meeting rather than the series.
  ///
  /// `event` is a link on `eventMessage`, not on `message`. A mailbox that
  /// does not hand the message over as its derived type answers the plain
  /// path with "Resource not found for the segment 'event'", so the cast
  /// is asked first: it names the type in the path and always parses. The
  /// plain path stays for mailboxes that refuse a cast.
  Future<String?> linkedEventId(String messageId) async {
    final id = _id(messageId);
    for (final path in [
      '$base/$_me/messages/$id/microsoft.graph.eventMessage/event',
      '$base/$_me/messages/$id/event',
    ]) {
      try {
        final json = await _get(
          Uri.parse(path).replace(queryParameters: {'\$select': 'id'}),
        );
        final eventId = json['id'];
        if (eventId is String && eventId.isNotEmpty) return eventId;
      } catch (_) {
        // Ask the next way.
      }
    }
    return null;
  }

  /// The event a meeting request is about, or null if this mailbox will
  /// not say which one it is: the message's own link to it
  /// ([linkedEventId]), and failing that the invitation's own UID, which
  /// finds the event on the calendar when automatic processing put it there
  /// without ever linking it back to the message.
  Future<String?> eventIdFor(String messageId, {String? iCalUid}) async {
    final linked = await linkedEventId(messageId);
    if (linked != null) return linked;
    if (iCalUid == null || iCalUid.isEmpty) return null;
    try {
      final json = await _get(Uri.parse('$base/$_me/events').replace(
        queryParameters: {
          '\$filter': "iCalUId eq '${iCalUid.replaceAll("'", "''")}'",
          '\$select': 'id',
          '\$top': '1',
        },
      ));
      final value = json['value'];
      if (value is List && value.isNotEmpty) {
        final first = value.first;
        if (first is Map) {
          final eventId = first['id'];
          if (eventId is String && eventId.isNotEmpty) return eventId;
        }
      }
    } catch (_) {
      // The calendar cannot be searched either.
    }
    return null;
  }

  /// Answer the invitation an event message carries: accept, tentatively
  /// accept or decline the event on the calendar, telling the organiser.
  /// Two calls, because the message knows its event and the event takes
  /// the answer.
  ///
  /// False when no event could be found to answer on, which is the
  /// caller's cue to send the reply as mail instead. A refused answer on
  /// an event that was found is an error and says so.
  Future<bool> respondToInvite(
    String messageId,
    InviteResponse response, {
    String? iCalUid,
    String note = '',
    bool send = true,
    TimeSpan? proposal,
  }) async {
    final eventId = await eventIdFor(messageId, iCalUid: iCalUid);
    if (eventId == null) return false;
    final action = switch (response) {
      InviteResponse.accepted => 'accept',
      InviteResponse.tentative => 'tentativelyAccept',
      InviteResponse.declined => 'decline',
    };
    String utc(DateTime t) =>
        t.toUtc().toIso8601String().replaceFirst(RegExp(r'Z$'), '');
    await _postNoContent(
      Uri.parse('$base/$_me/events/${_id(eventId)}/$action'),
      {
        // A new time goes with the answer only, so it is always sent.
        'sendResponse': send || proposal != null,
        if (note.trim().isNotEmpty) 'comment': note.trim(),
        if (proposal != null)
          'proposedNewTime': {
            'start': {'dateTime': utc(proposal.start), 'timeZone': 'UTC'},
            'end': {'dateTime': utc(proposal.end), 'timeZone': 'UTC'},
          },
      },
    );
    return true;
  }

  /// What Exchange says about each of [emails] before a message goes to
  /// them: see [MailTip]. With the mail permission the app already has.
  Future<List<MailTip>> mailTips(List<String> emails) async {
    if (emails.isEmpty) return const [];
    final json = await _post(Uri.parse('$base/$_me/getMailTips'), {
      'EmailAddresses': emails,
      'MailTipsOptions': 'automaticReplies, mailboxFullStatus, '
          'externalMemberCount, totalMemberCount, deliveryRestriction, '
          'recipientScope',
    }, reads: true);
    final value = json['value'];
    if (value is! List) return const [];
    return [
      for (final tip in value)
        if (tip is Map) ?mailTipFrom(tip.cast<String, Object?>()),
    ];
  }

  /// One of getMailTips' answers as a [MailTip], or null for one that
  /// names nobody.
  static MailTip? mailTipFrom(Map<String, Object?> tip) {
    final address = tip['emailAddress'];
    final email = address is Map ? address['address'] : null;
    if (email is! String || email.isEmpty) return null;
    final replies = tip['automaticReplies'];
    final message = replies is Map ? replies['message'] : null;
    final words = message is String
        ? htmlToText(message).replaceAll(RegExp(r'\s+'), ' ').trim()
        : '';
    final scope = '${tip['recipientScope'] ?? ''}'.toLowerCase();
    final members = tip['totalMemberCount'];
    return MailTip(
      email: email,
      autoReply: words.isEmpty
          ? null
          : (words.length > 140 ? '${words.substring(0, 139)}…' : words),
      external: scope.contains('external'),
      memberCount: members is int && members > 1 ? members : null,
      mailboxFull: tip['mailboxFull'] == true,
      restricted: tip['deliveryRestricted'] == true,
    );
  }

  /// A POST whose success is a 202 with nothing in it.
  Future<void> _postNoContent(Uri uri, Map<String, Object?> body) async {
    final response = await _exchange(http.Request('POST', uri)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(body));
    if (response.statusCode == 404) throw const GraphNotFound();
    if (response.statusCode >= 400) {
      throw _failureFor(response.statusCode, _errorOf(response));
    }
  }

  /// The message as MIME, which is what Graph's `$value` on a message is:
  /// the RFC 822 form, for an `.eml`. One character per byte, as
  /// [MailEngine.rawMessage] has it; decoding it as UTF-8 put a U+FFFD in
  /// place of every 8-bit byte that was not.
  Future<String> mime(String messageId) async =>
      latin1.decode(await mimeBytes(messageId));

  /// The same, as the bytes themselves.
  Future<Uint8List> mimeBytes(String messageId) =>
      _bytes(Uri.parse('$base/$_me/messages/${_id(messageId)}/\$value'));

  /// The bytes of one attachment.
  ///
  /// `/$value` rather than the JSON with contentBytes in it: the same data
  /// without a base64 round trip through a string, which for a 20MB file is
  /// the difference between a download and an out-of-memory.
  Future<Uint8List> attachmentBytes(String messageId, String attachmentId) =>
      _bytes(
        Uri.parse(
          '$base/$_me/messages/${_id(messageId)}'
          '/attachments/${Uri.encodeComponent(attachmentId)}/\$value',
        ),
      );

  /// Full text search across the mailbox, scoped to one folder, or in one
  /// part of each message where [field] names it.
  Future<List<GraphMessage>> search(
    String folderId,
    String query, {
    int top = 100,
    SearchField field = SearchField.all,
  }) async {
    // $search takes a quoted string and cannot be combined with $orderby;
    // Graph returns its own relevance order, which is what a search wants.
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages').replace(
        queryParameters: {
          '\$search': '"${searchString(query, field)}"',
          '\$select': headerFields,
          '\$expand': lastVerbExpand,
          '\$top': '$top',
        },
      ),
    );
    return _messagesFrom(json);
  }

  /// [search] across the whole mailbox at once, each hit with the folder
  /// it is in: a page of [top], and the link to the page after it where
  /// there are more, which [next] then asks for.
  Future<({List<GraphMessage> messages, Uri? next})> searchEverywhere(
    String query, {
    int top = 100,
    SearchField field = SearchField.all,
    Uri? next,
  }) async {
    final json = await _get(
      next ??
          Uri.parse('$base/$_me/messages').replace(
            queryParameters: {
              '\$search': '"${searchString(query, field)}"',
              '\$select': '$headerFields,parentFolderId',
              '\$expand': lastVerbExpand,
              '\$top': '$top',
            },
          ),
    );
    // Graph pages with an opaque link rather than a skip count.
    final link = json['@odata.nextLink'];
    return (
      messages: _messagesFrom(json),
      next: link is String ? Uri.parse(link) : null,
    );
  }

  /// The messages in a folder that carry [messageId] as their Message-ID,
  /// which is one as a rule: for mail a sync does not reach, which looks
  /// back by date (see GraphTransport.headersWithMessageIds).
  Future<List<GraphMessage>> withMessageId(
    String folderId,
    String messageId,
  ) async {
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages').replace(
        queryParameters: {
          '\$filter':
              "internetMessageId eq '${messageId.replaceAll("'", "''")}'",
          '\$select': headerFields,
          '\$expand': lastVerbExpand,
        },
      ),
    );
    return _messagesFrom(json);
  }

  /// [withMessageId] in the whole mailbox, each message with its folder:
  /// one request, whatever folder it was filed in.
  Future<List<GraphMessage>> withMessageIdEverywhere(String messageId) async {
    final json = await _get(
      Uri.parse('$base/$_me/messages').replace(queryParameters: {
        '\$filter':
            "internetMessageId eq '${messageId.replaceAll("'", "''")}'",
        '\$select': '$headerFields,parentFolderId',
        '\$expand': lastVerbExpand,
      }),
    );
    return _messagesFrom(json);
  }

  /// The newest [top] messages in a folder that [filter] keeps, newest
  /// first.
  ///
  /// A `$filter` sorted by date, with the date first in it: Graph refuses
  /// an `$orderby` on a property the filter does not start with
  /// (InefficientFilter), so every date there is, and then the clause.
  /// To me is a `$search` on the To line instead, as Graph filters on no
  /// recipient; a search has its own order, so it is put in date order
  /// here.
  Future<List<GraphMessage>> filtered(
    String folderId,
    MessageFilter filter, {
    required String ownAddress,
    int top = 100,
  }) async {
    final clause = switch (filter) {
      MessageFilter.all => null,
      MessageFilter.unread => 'isRead eq false',
      MessageFilter.flagged => "flag/flagStatus eq 'flagged'",
      MessageFilter.attachments => 'hasAttachments eq true',
      MessageFilter.toMe => null,
    };
    final query = filter == MessageFilter.toMe
        ? {
            '\$search': '"to:${ownAddress.trim().replaceAll('"', '')}"',
            '\$select': headerFields,
            '\$expand': lastVerbExpand,
            '\$top': '$top',
          }
        : {
            if (clause != null)
              '\$filter':
                  'receivedDateTime ge 1900-01-01T00:00:00Z and $clause',
            '\$orderby': 'receivedDateTime desc',
            '\$select': headerFields,
            '\$expand': lastVerbExpand,
            '\$top': '$top',
          };
    final json = await _get(
      Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages')
          .replace(queryParameters: query),
    );
    return [..._messagesFrom(json)]
      ..sort((a, b) => b.received.compareTo(a.received));
  }

  /// Every flagged message in the mailbox, whatever folder it is in, the
  /// newest [top]: Outlook's Flagged email. Each with its folder and the
  /// day its flag is due.
  Future<List<GraphMessage>> flaggedEverywhere({int top = 100}) async {
    final json = await _get(
      Uri.parse('$base/$_me/messages').replace(queryParameters: {
        '\$filter': "receivedDateTime ge 1900-01-01T00:00:00Z and "
            "flag/flagStatus eq 'flagged'",
        '\$orderby': 'receivedDateTime desc',
        '\$select': '$headerFields,parentFolderId',
        '\$expand': lastVerbExpand,
        '\$top': '$top',
      }),
    );
    return _messagesFrom(json);
  }

  /// What goes between the quotes of `$search`: the words as typed for a
  /// search of everything, or each word under the KQL property for the
  /// part of the message asked for (`from:dana from:levi`), which Graph's
  /// search takes and ANDs. Quotes in the words are escaped so they cannot
  /// close the string.
  static String searchString(String query, SearchField field) {
    final escaped = query.trim().replaceAll('"', r'\"');
    final property = switch (field) {
      SearchField.all => null,
      SearchField.from => 'from',
      SearchField.to => 'to',
      SearchField.subject => 'subject',
      SearchField.body => 'body',
      SearchField.attachment => 'attachment',
    };
    if (property == null) return escaped;
    return [
      for (final word in escaped.split(RegExp(r'\s+')))
        if (word.isNotEmpty) '$property:$word',
    ].join(' ');
  }

  Future<void> setRead(String messageId, bool isRead) =>
      _one(GraphRequest.read(messageId, isRead));

  Future<void> setFlagged(String messageId, bool isFlagged) =>
      _one(GraphRequest.flagged(messageId, isFlagged));

  /// Record what was just done to a message, [verb] at [at], as Outlook
  /// records its own replies and forwards, and says "You replied on ..."
  /// from the two.
  Future<void> setLastVerb(
    String messageId,
    int verb, {
    required DateTime at,
  }) =>
      _one(GraphRequest.lastVerb(messageId, verb, at: at));

  /// Move a message, returning its new id.
  ///
  /// Graph reissues the id on a move, so the caller has to take the new one:
  /// the old id stops resolving the moment this returns.
  Future<String?> move(String messageId, String destinationFolderId) async {
    final json = await _one(GraphRequest.move(messageId, destinationFolderId));
    final id = json['id'];
    return id is String ? id : null;
  }

  Future<void> delete(String messageId) =>
      _one(GraphRequest.delete(messageId));

  // --- many at once ----------------------------------------------------------

  /// How many requests one `$batch` may carry. Graph takes no more.
  static const batchSize = 20;

  /// Send [requests] together, twenty to a request, and answer with what
  /// each came back with, in the order given.
  ///
  /// One round trip for twenty. Sixty messages selected and deleted were
  /// sixty requests one after another, fifteen seconds and more on a
  /// phone, and emptying a Deleted Items of thousands took minutes.
  ///
  /// A batch answers 200 whatever happened inside it, and Graph throttles
  /// the requests in it one by one, so each carries its own status. One
  /// that got a 429 or a 5xx is sent again after the longest wait any of
  /// them asked for, as in [wellKnownFolderIds], and after
  /// [maxThrottleRetries] it is left as the failure it is.
  ///
  /// Never throws. A request that went wrong answers with the failure it
  /// would have thrown sent alone, and one that was never sent, because
  /// its batch could not be, with why: what happened to the rest is still
  /// known, which a move part way through has to say. One request on its
  /// own goes as itself; a batch of one is the same request with more
  /// around it.
  Future<List<GraphAnswer>> batch(List<GraphRequest> requests) async {
    if (requests.length == 1) {
      try {
        return [(json: await _one(requests.single), failure: null)];
      } on Exception catch (e) {
        return [(json: const {}, failure: e)];
      }
    }
    final answers = List<GraphAnswer?>.filled(requests.length, null);
    for (var start = 0; start < requests.length; start += batchSize) {
      final end = start + batchSize < requests.length
          ? start + batchSize
          : requests.length;
      try {
        await _batchOf(
          requests,
          [for (var i = start; i < end; i++) i],
          answers,
        );
      } on Exception catch (e) {
        for (var i = start; i < requests.length; i++) {
          answers[i] ??= (json: const {}, failure: e);
        }
        break;
      }
    }
    return [for (final answer in answers) answer!];
  }

  /// One `$batch` of the [requests] [numbered], with the answers put in
  /// [answers], and those throttled or failing asked again.
  Future<void> _batchOf(
    List<GraphRequest> requests,
    List<int> numbered,
    List<GraphAnswer?> answers,
  ) async {
    var asking = numbered;
    for (var attempt = 0;; attempt++) {
      final json = await _post(Uri.parse('$base/\$batch'), {
        'requests': [
          for (final i in asking)
            {
              'id': '$i',
              'method': requests[i].method,
              'url': _at(requests[i].path),
              if (requests[i].body case final body?) ...{
                'headers': {'Content-Type': 'application/json'},
                'body': body,
              },
            },
        ],
        // A batch of questions alone, a sync's importance or files of
        // several messages, changes nothing: counted as a change, it kept
        // folder listings from being shared just as the mailbox was
        // busiest.
      }, reads: asking.every((i) => requests[i].method == 'GET'));
      final responses = json['responses'];
      final byId = {
        for (final entry in responses is List ? responses : const [])
          if (entry is Map) '${entry['id']}': entry,
      };

      final again = <int>[];
      var wait = Duration.zero;
      for (final i in asking) {
        final entry = byId['$i'];
        final status = entry?['status'];
        final body = entry?['body'] is Map
            ? (entry!['body'] as Map).cast<String, Object?>()
            : const <String, Object?>{};
        final Exception? failure;
        if (status is! int) {
          failure = const GraphUnavailable(
            'Microsoft left part of the request unanswered. Try again.',
          );
        } else if (status >= 200 && status < 300) {
          failure = null;
        } else if (status == 404) {
          failure = const GraphNotFound();
        } else {
          failure = _failureFor(status, body);
        }
        answers[i] = (json: body, failure: failure);
        // Throttled, failing, or left out: no answer yet, rather than one.
        if (status is! int || status == 429 || status >= 500) {
          again.add(i);
          final asked = _innerRetryAfter(entry?['headers']);
          if (asked > wait) wait = asked;
        }
      }
      if (again.isEmpty ||
          attempt >= maxThrottleRetries ||
          wait > maxThrottleWait) {
        return;
      }
      await _waitOut(wait, '${again.length} of a batch');
      asking = again;
    }
  }

  /// Put a MIME message into a folder, for drafts and for filing a copy,
  /// and answer with its id.
  ///
  /// An answer without one is not taken for saved: a draft Save draft
  /// cannot find again is no better than one that is not there, and the
  /// copy it replaces is deleted once this returns.
  Future<String> createMessage(String folderId, String mimeText) async {
    final json = await _send(
      http.Request(
        'POST',
        Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages'),
      )
        ..headers['Content-Type'] = 'text/plain'
        ..body = base64Encode(utf8.encode(mimeText)),
    );
    final id = json['id'];
    if (id is! String || id.isEmpty) {
      throw const ConnectionFailed(
        'Microsoft did not say it had saved the message. Try again.',
      );
    }
    return id;
  }

  /// PidTagMessageFlags, PidTagMessageDeliveryTime and PidTagClientSubmitTime:
  /// whether a message is a draft, and when it arrived and was sent. Graph
  /// has no writable property of its own for any of them.
  static const messageFlagsProperty = 'Integer 0x0E07';
  static const deliveryTimeProperty = 'SystemTime 0x0E06';
  static const submitTimeProperty = 'SystemTime 0x0039';

  /// File a message that came from another account into a folder, as the
  /// received mail it is, and answer with its id.
  ///
  /// [message] is Graph's JSON, not MIME. Graph makes a draft of anything
  /// created from MIME and has no way to unmake one, so a message moved in
  /// that way showed as a draft, opened for editing, and could be sent
  /// again. In JSON, [messageFlagsProperty] can be set as the message is
  /// created, which is the one moment Exchange lets it be.
  ///
  /// Its Message-ID goes with it where Graph will take one. If Graph turns
  /// the message away with it, it is filed without: the message matters
  /// more than the header.
  ///
  /// Its sender likewise, and before the Message-ID: turned away with one
  /// for any reason (a 4xx, which makes nothing), it goes again without,
  /// as it went before it had one, the Message-ID still with it. Not after
  /// a fault of Graph's own, which may have made the message: tried again,
  /// it could be there twice.
  Future<String> fileMessage(
    String folderId,
    Map<String, Object?> message,
  ) async {
    final uri = Uri.parse('$base/$_me/mailFolders/${_id(folderId)}/messages');
    http.Request post(Map<String, Object?> body) => http.Request('POST', uri)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(body);

    var tried = message;
    var response = await _exchange(post(tried));
    final status = response.statusCode;
    // Throttling, which _exchange waits out, is no refusal of what the
    // message says.
    if (status >= 400 && status < 500 && status != 429 &&
        tried.containsKey('sender')) {
      debugPrint('[myemail] filed without its sender: '
          '${_errorOf(response)}');
      tried = {...tried}..remove('sender');
      response = await _exchange(post(tried));
    }
    if (response.statusCode == 400 &&
        tried.containsKey('internetMessageId')) {
      debugPrint('[myemail] filed without its Message-ID: '
          '${_errorOf(response)}');
      response = await _exchange(
        post({...tried}..remove('internetMessageId')),
      );
    }
    final id = _json(response)['id'];
    if (id is! String || id.isEmpty) {
      throw const ConnectionFailed(
        'Microsoft took the message but did not say where it put it.',
      );
    }
    return id;
  }

  /// What one request carries of a file before it goes up in pieces
  /// instead: base64 adds a third, and Graph takes 4 MB a request.
  static const maxPostedAttachmentBytes = 3 * 1024 * 1024;

  /// The same for a whole message given to [createMessage] as MIME, which
  /// goes up as base64 too.
  static const maxPostedMimeBytes = 3 * 1024 * 1024;

  /// What one PUT of an upload session carries: ten of the 320 KiB pieces
  /// Microsoft wants every chunk but the last to be a multiple of.
  static const uploadChunkBytes = 327680 * 10;

  /// Put a file on a message already in the mailbox: in one request where
  /// it fits, and through an upload session where it does not. A picture
  /// shown in the body keeps its [contentId], so the body still finds it.
  Future<void> attach(
    String messageId, {
    required String name,
    required String contentType,
    required Uint8List bytes,
    String? contentId,
  }) async {
    final attachments = '$base/$_me/messages/${_id(messageId)}/attachments';
    final inline = {
      if (contentId != null) ...{'isInline': true, 'contentId': contentId},
    };
    if (bytes.length <= maxPostedAttachmentBytes) {
      await _post(Uri.parse(attachments), {
        '@odata.type': '#microsoft.graph.fileAttachment',
        'name': name,
        'contentType': contentType,
        'contentBytes': base64Encode(bytes),
        ...inline,
      });
      return;
    }

    final session = await _post(
      Uri.parse('$attachments/createUploadSession'),
      {
        'AttachmentItem': {
          'attachmentType': 'file',
          'name': name,
          'size': bytes.length,
          'contentType': contentType,
          ...inline,
        },
      },
    );
    final url = session['uploadUrl'];
    if (url is! String || url.isEmpty) {
      throw ConnectionFailed('Microsoft would not take $name.');
    }
    // The upload URL carries its own authorisation, and a bearer token sent
    // with it is refused.
    final target = Uri.parse(url);
    for (var start = 0; start < bytes.length; start += uploadChunkBytes) {
      final end = start + uploadChunkBytes < bytes.length
          ? start + uploadChunkBytes
          : bytes.length;
      final request = http.Request('PUT', target)
        ..headers['Content-Range'] = 'bytes $start-${end - 1}/${bytes.length}'
        ..bodyBytes = bytes.sublist(start, end);
      final http.Response response;
      try {
        response = await answeredInTime(
          _client.send(request),
          uploading: end - start,
        );
      } on Exception catch (e) {
        throw GraphUnavailable('Could not reach Microsoft. ($e)');
      }
      // 200 and 202 take a chunk and ask for the next; 201 is the last.
      if (response.statusCode >= 400) {
        throw _failureFor(response.statusCode, _errorOf(response));
      }
    }
  }

  // --- plumbing --------------------------------------------------------------

  /// Graph ids are long, opaque and contain characters that mean something in
  /// a URL. They go through here every time.
  static String _id(String id) => Uri.encodeComponent(id);

  static List<GraphMessage> _messagesFrom(Map<String, Object?> json) {
    final values = json['value'];
    if (values is! List) return const [];
    return [
      for (final entry in values)
        if (entry is Map)
          ?GraphMessage.fromJson(entry.cast<String, Object?>()),
    ];
  }

  Future<Map<String, Object?>> _get(Uri uri) =>
      _send(http.Request('GET', uri));

  /// [request] sent alone, as any other request is.
  Future<Map<String, Object?>> _one(GraphRequest request) {
    final sent =
        http.Request(request.method, Uri.parse('$base${_at(request.path)}'));
    final body = request.body;
    if (body != null) {
      sent
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode(body);
    }
    return _send(sent);
  }

  /// A response that is a file rather than JSON.
  ///
  /// Its own path because [_send] decodes what comes back, and an attachment
  /// is bytes: decoding a PDF as UTF-8 and re-encoding it produces something
  /// that is the right length and opens in nothing.
  Future<Uint8List> _bytes(Uri uri) async {
    final response = await _exchange(http.Request('GET', uri));
    if (response.statusCode == 404) throw const GraphNotFound();
    if (response.statusCode >= 400) {
      throw _failureFor(response.statusCode, _errorOf(response));
    }
    return response.bodyBytes;
  }

  /// Let go of the connection. Only one made here: a client handed in is
  /// closed by its owner.
  void close() {
    _own?.close();
    _own = null;
  }

  /// [reads] for a POST that only asks, which is not a change; see
  /// [changeMark].
  Future<Map<String, Object?>> _post(
    Uri uri,
    Map<String, Object?> body, {
    bool waitIfBusy = true,
    bool reads = false,
  }) =>
      _send(
        http.Request('POST', uri)
          ..headers['Content-Type'] = 'application/json'
          ..body = jsonEncode(body),
        waitIfBusy: waitIfBusy,
        reads: reads,
      );

  Future<Map<String, Object?>> _patch(Uri uri, Map<String, Object?> body) =>
      _send(http.Request('PATCH', uri)
        ..headers['Content-Type'] = 'application/json'
        ..body = jsonEncode(body));

  Future<Map<String, Object?>> _delete(Uri uri) =>
      _send(http.Request('DELETE', uri));

  /// The account's token, with a refresh that could not reach Microsoft
  /// read as what it is: no connection. See [SignInUnreachable].
  Future<String> _token({bool force = false}) async {
    try {
      return await accessToken(force: force);
    } on SignInUnreachable catch (e) {
      throw GraphUnavailable(e.message);
    }
  }

  /// Send what [build] makes with the account's token, and once more with a
  /// freshly refreshed one if Microsoft turns the first away.
  ///
  /// A token can look good here and not be: a clock running a few minutes
  /// slow, or Microsoft withdrawing it early. A 401 went straight to "sign
  /// in again", for up to an hour, when one refresh would have done. A
  /// second 401 is the real thing. [build] is called for each try because
  /// a request cannot be sent twice.
  Future<http.Response> _authorised(http.Request Function() build) async {
    for (var forced = false;; forced = true) {
      final request = build()
        ..headers['Authorization'] = 'Bearer ${await _token(force: forced)}';
      final http.Response response;
      try {
        response = await _inTurn(() => answeredInTime(
              _client.send(request),
              uploading: request.contentLength,
            ));
      } on Exception catch (e) {
        throw GraphUnavailable('Could not reach Microsoft. ($e)');
      }
      if (response.statusCode != 401 || forced) return response;
    }
  }

  /// Send [request], waiting out any throttling Graph asks for.
  ///
  /// Every request goes through here, whatever it answers with: JSON for
  /// most, a file for an attachment or an `.eml`, nothing at all for an
  /// invitation answer. The last two used to go round it, so a throttled
  /// download or answer failed at once where everything else waited.
  ///
  /// With [waitIfBusy] false a throttle is handed straight back, for a
  /// caller with an answer from before that it would rather use.
  Future<http.Response> _exchange(
    http.Request request, {
    bool waitIfBusy = true,
    bool reads = false,
  }) async {
    // Anything but a GET may change the mailbox, and is counted as it goes
    // and as it ends, answered or not; see [changeMark].
    final changes = !reads && request.method != 'GET';
    if (changes) _changeMark++;
    try {
      for (var attempt = 0;; attempt++) {
        // Copies, so the one given is never sent and can be copied again.
        final response = await _authorised(() => _copyOf(request));

        // Throttled, and Graph has said how long to wait. Waiting it out is
        // the whole remedy, and doing it here means nothing above this ever
        // has to know it happened.
        final wait = _retryAfter(response);
        if (wait == null || !waitIfBusy || attempt >= maxThrottleRetries) {
          return response;
        }
        await _waitOut(
            wait, '${request.method} ${graphPathForLog(request.url)}');
      }
    } finally {
      if (changes) _changeMark++;
    }
  }

  Future<Map<String, Object?>> _send(
    http.Request request, {
    bool waitIfBusy = true,
    bool reads = false,
  }) async =>
      _json(await _exchange(request, waitIfBusy: waitIfBusy, reads: reads));

  /// What Graph answered, as JSON, or the failure it amounts to.
  ///
  /// A refusal is a refusal whatever it carries. An empty one used to read
  /// as an empty success: a draft that was never created was taken for
  /// saved, and the copy it replaced deleted; a move that never happened
  /// dropped the message from the list.
  static Map<String, Object?> _json(http.Response response) {
    if (response.statusCode == 404) throw const GraphNotFound();
    if (response.statusCode >= 400) {
      throw _failureFor(response.statusCode, _errorOf(response));
    }
    if (response.statusCode == 204 || response.body.isEmpty) {
      return const {};
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      // A page from something in between, a network's sign-in page or a
      // proxy, more often than Microsoft: one that passes.
      throw GraphUnavailable(
        'Microsoft answered with something that was not JSON '
        '(HTTP ${response.statusCode}).',
      );
    }
    return decoded is Map
        ? decoded.cast<String, Object?>()
        : <String, Object?>{};
  }

  /// Graph's error envelope from a response that is not otherwise JSON, or
  /// nothing if it has none.
  static Map<String, Object?> _errorOf(http.Response response) {
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map) return decoded.cast<String, Object?>();
    } on FormatException {
      // Not JSON. The status is all there is.
    }
    return const {};
  }

  static Future<void> _realSleep(Duration d) => Future<void>.delayed(d);

  /// How long to wait before trying again, or null if trying again is not the
  /// answer.
  ///
  /// Graph sends Retry-After in seconds on a 429 and often on a 503. Without
  /// the header a short pause is still better than failing, because both of
  /// those are conditions that pass.
  static Duration? _retryAfter(http.Response response) {
    if (response.statusCode != 429 && response.statusCode != 503) return null;
    final header = response.headers['retry-after'];
    final seconds = header == null ? null : int.tryParse(header.trim());
    final wait = Duration(seconds: seconds ?? 2);
    // Graph occasionally asks for minutes. Sitting there is worse than saying
    // what happened, so past the cap it is reported instead.
    return wait > maxThrottleWait ? null : wait;
  }

  /// An http.Request cannot be sent twice, so a retry needs its own.
  static http.Request _copyOf(http.Request original) {
    final copy = http.Request(original.method, original.url)
      ..bodyBytes = original.bodyBytes;
    copy.headers.addAll(original.headers);
    return copy;
  }

  static Exception _failureFor(int status, Map<String, Object?> json) {
    String? code;
    String? detail;
    final error = json['error'];
    if (error is Map) {
      code = error['code'] as String?;
      detail = error['message'] as String?;
    }

    if (status == 401 || code == 'InvalidAuthenticationToken') {
      return const AuthenticationFailed(
        'The sign-in for this account is no longer accepted. Open Settings, '
        'Accounts and sign in again.',
      );
    }
    if (status == 403) {
      return const AccessDenied(
        'Microsoft would not let the app do that with this account. If it is '
        'a work or school account, an administrator may need to approve the '
        'app for your organisation.',
      );
    }
    if (status == 413) {
      // Larger than Graph takes in one request. Trying again sends the same
      // request, so it is not offered.
      return SendFailed(
        'That is more than Microsoft accepts in one piece '
        '(${code ?? 'HTTP 413'}).',
      );
    }
    if (status == 429 || status >= 500) {
      // Worth retrying, so it reads as a connection problem rather than as
      // something the person did.
      return GraphUnavailable(
        status == 429
            ? 'Microsoft is rate limiting this account. Try again shortly.'
            : 'Microsoft is having trouble (HTTP $status). Try again shortly.',
      );
    }
    // Graph's own sentence, kept. Without it a refusal reads as
    // "Microsoft refused the request (BadRequest)", which says only that
    // something was wrong with a request the person never made, and leaves
    // whoever has to fix it nothing to go on.
    return ConnectionFailed(
      'Microsoft refused the request (${code ?? 'HTTP $status'})'
      '${detail == null || detail.isEmpty ? '' : ': $detail'}',
    );
  }
}

/// One request to Graph about one message, as it goes alone or as one of
/// a `$batch`: a method, a path under [GraphMailApi.base], and the JSON it
/// carries, if any. Made here, so the shape of each is written once for
/// both.
class GraphRequest {
  const GraphRequest(this.method, this.path, [this.body]);

  GraphRequest.read(String messageId, bool isRead)
      : this('PATCH', _messagePath(messageId), {'isRead': isRead});

  GraphRequest.flagged(String messageId, bool isFlagged)
      : this('PATCH', _messagePath(messageId), {
          'flag': {'flagStatus': isFlagged ? 'flagged' : 'notFlagged'},
        });

  /// Outlook's Follow Up: flagged and due on [due], or marked complete at
  /// [now]. For a flag with no date, [GraphRequest.flagged]: see
  /// `GraphTransport.storeFollowUp`.
  GraphRequest.followUp(
    String messageId, {
    DateTime? due,
    bool complete = false,
    DateTime? now,
  }) : this('PATCH', _messagePath(messageId), {
          'flag': followUpFlag(due: due, complete: complete, now: now),
        });

  /// The flag [GraphRequest.followUp] sends. A due day goes as noon UTC on
  /// that day, which is the same day on every clock within eleven hours of
  /// UTC, Outlook's included; Graph wants a start with a due, so the day is
  /// both.
  static Map<String, Object?> followUpFlag({
    DateTime? due,
    bool complete = false,
    DateTime? now,
  }) {
    if (complete) {
      final at = (now ?? DateTime.now()).toUtc().toIso8601String();
      return {
        'flagStatus': 'complete',
        'completedDateTime': {
          'dateTime': at.replaceFirst(RegExp(r'Z$'), ''),
          'timeZone': 'UTC',
        },
      };
    }
    if (due == null) return {'flagStatus': 'flagged'};
    String two(int n) => n.toString().padLeft(2, '0');
    final noon = {
      'dateTime': '${due.year}-${two(due.month)}-${two(due.day)}T12:00:00',
      'timeZone': 'UTC',
    };
    return {
      'flagStatus': 'flagged',
      'startDateTime': noon,
      'dueDateTime': noon,
    };
  }

  /// See [GraphMailApi.setLastVerb].
  GraphRequest.lastVerb(String messageId, int verb, {required DateTime at})
      : this('PATCH', _messagePath(messageId), {
          'singleValueExtendedProperties': [
            {'id': GraphMailApi.lastVerbProperty, 'value': '$verb'},
            {
              'id': GraphMailApi.lastVerbTimeProperty,
              'value': at.toUtc().toIso8601String(),
            },
            {
              'id': GraphMailApi.iconIndexProperty,
              'value': verb == 104 ? '262' : '261',
            },
          ],
        });

  /// Answered with the message where it went, under its new id.
  GraphRequest.move(String messageId, String destinationFolderId)
      : this('POST', '${_messagePath(messageId)}/move',
            {'destinationId': destinationFolderId});

  GraphRequest.delete(String messageId)
      : this('DELETE', _messagePath(messageId));

  /// The files on a message, described and not downloaded: see
  /// [GraphMailApi.attachments] for why the selection matters.
  GraphRequest.attachments(String messageId)
      : this('GET', '${_messagePath(messageId)}/attachments'
            '?\$select=id,name,contentType,size,isInline');

  final String method;
  final String path;
  final Map<String, Object?>? body;

  static String _messagePath(String messageId) =>
      '/me/messages/${GraphMailApi._id(messageId)}';
}

/// What one request of [GraphMailApi.batch] came back with: its JSON, and
/// the failure it amounts to where it did not work.
typedef GraphAnswer = ({Map<String, Object?> json, Exception? failure});

/// What [GraphMailApi.wellKnownFolderIds] found: well-known name to folder
/// id, and whether every name was answered. Not [whole] where one the
/// account's own mailbox must have was refused every time it was asked:
/// good for the listing in hand, not to be kept.
typedef WellKnownAnswer = ({Map<String, String> ids, bool whole});

/// One file on a message, as Graph describes it.
class GraphAttachment {
  const GraphAttachment({
    required this.id,
    required this.name,
    required this.mimeType,
    required this.sizeBytes,
    required this.isInline,
    this.isItem = false,
  });

  final String id;
  final String name;
  final String mimeType;
  final int sizeBytes;
  final bool isInline;

  /// An Outlook item rather than a file: most often an email dragged into
  /// the message. Its name is the item's subject, with no extension, and
  /// it has no media type; its `$value` is the item as MIME.
  final bool isItem;
}

/// Microsoft could not be reached, or could not answer: no network, a
/// request that timed out, a throttle that outlasted its retries, a server
/// fault. A failure that passes, unlike a refusal, which is a plain
/// [ConnectionFailed] and says the same thing every time it is asked.
///
/// Told apart so that what is only nice to have, a message's invitation,
/// can do without an answer Microsoft refused, and still not be taken for
/// absent on the strength of one it never gave.
class GraphUnavailable extends ServerUnreachable {
  const GraphUnavailable(super.message);
}

/// The message or folder is not there. Usually means deleted elsewhere.
class GraphNotFound implements Exception {
  const GraphNotFound();
  @override
  String toString() => 'Not found';
}

class GraphFolder {
  const GraphFolder({
    required this.id,
    required this.displayName,
    required this.parentId,
    required this.childFolderCount,
    required this.total,
    required this.unread,
  });

  final String id;
  final String displayName;
  final String? parentId;
  final int childFolderCount;
  final int total;
  final int unread;

  static GraphFolder? fromJson(Map<String, Object?> json) {
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;
    return GraphFolder(
      id: id,
      displayName: json['displayName'] is String
          ? json['displayName'] as String
          : '(unnamed)',
      parentId:
          json['parentFolderId'] is String ? json['parentFolderId'] as String : null,
      childFolderCount: _int(json['childFolderCount']),
      total: _int(json['totalItemCount']),
      unread: _int(json['unreadItemCount']),
    );
  }
}

class GraphMessage {
  const GraphMessage({
    required this.id,
    required this.subject,
    required this.fromEmail,
    required this.fromName,
    required this.to,
    required this.received,
    this.cc = const [],
    this.replyTo = const [],
    this.isMeeting = false,
    required this.isRead,
    required this.isFlagged,
    required this.hasAttachments,
    required this.preview,
    this.internetMessageId,
    this.lastVerb,
    this.iconIndex,
    this.conversationId,
    this.sizeBytes,
    this.importance = Importance.normal,
    this.parentFolderId,
    this.flagDue,
  });

  final String id;
  final String subject;

  /// The folder it is in, where asked for: see
  /// [GraphMailApi.flaggedEverywhere].
  final String? parentFolderId;

  /// The day its flag is due, where it has one: Outlook's Follow Up.
  final DateTime? flagDue;

  /// High, normal or low, sent with every row.
  final Importance importance;
  final String fromEmail;
  final String? fromName;
  final List<({String email, String? name})> to;

  /// Everyone copied openly. Comes with the list row, so it costs nothing.
  final List<({String email, String? name})> cc;

  /// Where replies are asked to go. Empty when the message did not say.
  final List<({String email, String? name})> replyTo;

  /// A meeting request, change or cancellation. Graph types these as a
  /// derived kind of message and says so in the list row itself.
  final bool isMeeting;
  final DateTime received;
  final bool isRead;
  final bool isFlagged;
  final bool hasAttachments;
  final String preview;
  final String? internetMessageId;

  /// What was last done to it: one of the verbs on [GraphMailApi], or
  /// another Exchange keeps. Null where nothing has been, or where the row
  /// was read without asking.
  final int? lastVerb;

  /// The icon Outlook draws beside it: [GraphMailApi.iconReplied] or
  /// [GraphMailApi.iconForwarded] after a reply or a forward, another
  /// number otherwise, null where nothing has been done to it. Outlook on
  /// a desktop sets this on a forward and not always the verb, so the two
  /// are read together.
  final int? iconIndex;

  /// Exchange's conversation, on every row. See
  /// [MailMessage.conversationId].
  final String? conversationId;

  /// The whole message's size in bytes: see [GraphMailApi.messageSizeProperty].
  /// Null where Graph did not send it.
  final int? sizeBytes;

  static GraphMessage? fromJson(Map<String, Object?> json) {
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;

    final from = _address(json['from']);
    return GraphMessage(
      id: id,
      subject: json['subject'] is String && (json['subject'] as String).isNotEmpty
          ? json['subject'] as String
          : '(No subject)',
      fromEmail: from?.email ?? '',
      fromName: from?.name,
      to: [
        if (json['toRecipients'] is List)
          for (final r in json['toRecipients'] as List) ?_address(r),
      ],
      cc: [
        if (json['ccRecipients'] is List)
          for (final r in json['ccRecipients'] as List) ?_address(r),
      ],
      replyTo: [
        if (json['replyTo'] is List)
          for (final r in json['replyTo'] as List) ?_address(r),
      ],
      isMeeting: GraphMailApi.isMeetingMessage(json),
      received: DateTime.tryParse('${json['receivedDateTime']}')?.toUtc() ??
          DateTime.now().toUtc(),
      isRead: json['isRead'] == true,
      // Graph models a flag as an object with a status. "complete" is a
      // follow-up done with, which Outlook's Flagged list leaves out, and
      // Mark complete here is how one is done with: it is no longer
      // flagged.
      isFlagged: json['flag'] is Map &&
          '${(json['flag'] as Map)['flagStatus']}'.toLowerCase() == 'flagged',
      hasAttachments: json['hasAttachments'] == true,
      preview: json['bodyPreview'] is String ? json['bodyPreview'] as String : '',
      internetMessageId: json['internetMessageId'] is String
          ? json['internetMessageId'] as String
          : null,
      lastVerb: _property(
        json['singleValueExtendedProperties'],
        GraphMailApi.lastVerbProperty,
      ),
      iconIndex: _property(
        json['singleValueExtendedProperties'],
        GraphMailApi.iconIndexProperty,
      ),
      conversationId: json['conversationId'] is String &&
              (json['conversationId'] as String).isNotEmpty
          ? json['conversationId'] as String
          : null,
      sizeBytes: _property(
        json['singleValueExtendedProperties'],
        GraphMailApi.messageSizeProperty,
      ),
      importance: Importance.fromGraph(json['importance']),
      parentFolderId: json['parentFolderId'] is String
          ? json['parentFolderId'] as String
          : null,
      flagDue: json['flag'] is Map
          ? dueDayOf((json['flag'] as Map)['dueDateTime'])
          : null,
    );
  }

  /// A flag's due date as the day it means. One in UTC is read as that
  /// moment on this phone's clock, which is the day for both a day set
  /// here (noon UTC) and one set in Outlook (midnight where Outlook is,
  /// converted); one in a named zone is the day it says.
  static DateTime? dueDayOf(Object? value) {
    if (value is! Map) return null;
    final text = value['dateTime'];
    if (text is! String || text.length < 10) return null;
    final zone = '${value['timeZone'] ?? ''}';
    if (zone.isEmpty || zone.toUpperCase() == 'UTC') {
      final at = DateTime.tryParse(text.endsWith('Z') ? text : '${text}Z');
      if (at == null) return null;
      final local = at.toLocal();
      return DateTime(local.year, local.month, local.day);
    }
    final day = DateTime.tryParse(text.substring(0, 10));
    return day == null ? null : DateTime(day.year, day.month, day.day);
  }

  /// One of a row's extended properties, by id, as a number. Absent
  /// altogether on a message nothing has been done to, and sent as a
  /// string, as Graph sends every extended property's value.
  ///
  /// Matched by meaning, not spelling: Graph writes the id back in a form
  /// of its own, the tag without its leading zeros ('Integer 0xe08' for
  /// 'Integer 0x0E08' asked), so a message size compared as text was never
  /// found.
  static int? _property(Object? properties, String wanted) {
    if (properties is! List) return null;
    final key = GraphMailApi.propertyKey(wanted);
    for (final p in properties) {
      if (p is! Map) continue;
      if (GraphMailApi.propertyKey('${p['id']}') != key) continue;
      return int.tryParse('${p['value']}'.trim());
    }
    return null;
  }


  static ({String email, String? name})? _address(Object? value) {
    if (value is! Map) return null;
    final inner = value['emailAddress'];
    if (inner is! Map) return null;
    final email = inner['address'];
    if (email is! String || email.isEmpty) return null;
    final name = inner['name'];
    return (email: email, name: name is String && name.isNotEmpty ? name : null);
  }
}

class GraphBody {
  const GraphBody({
    this.html,
    this.text,
    this.hasAttachments = false,
    this.isEventMessage = false,
  });

  final String? html;
  final String? text;
  final bool hasAttachments;

  /// A meeting request, cancellation or reply: Graph types it so, and its
  /// invitation is in its MIME rather than its body.
  final bool isEventMessage;
}

int _int(Object? value) => value is int ? value : 0;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import '../../domain/folder_role.dart';
import '../../domain/mail_attachment.dart';
import '../../domain/mail_message.dart';
import '../imap/imap_mapping.dart';
import '../../domain/calendar_invite.dart';
import '../../domain/draft.dart' show SendFailed;
import 'package:enough_mail/enough_mail.dart' as em;
import '../compose/mime_parts.dart' show attachmentsInMime, mimeWithoutFiles;
import '../imap/imap_transport.dart';
import '../mail_engine.dart';
import 'filed_message.dart';
import 'graph_id_map.dart';
import 'graph_mail_api.dart';
import 'well_known_folder_store.dart';

/// The app's mail transport, over Microsoft Graph.
///
/// Implements the same port the IMAP transport does, so everything above it —
/// the folder sync, the cache, the offline reads, the notification
/// watermarks, search, the whole UI — works against a Microsoft account with
/// no changes at all. That was the point of choosing this shape over a second
/// engine: the sync is the part with the subtle bugs already beaten out of it.
///
/// Why Graph rather than IMAP for these accounts: IMAP and SMTP are what
/// Microsoft calls legacy authentication, they are disabled by default on new
/// tenants, and an organisation with security defaults on blocks them at the
/// tenant level whatever the per-mailbox setting says. A work mailbox
/// therefore often cannot be reached over IMAP at all, and nothing the app
/// does can change that. Graph is the route Microsoft supports.
///
/// Two mismatches are worth knowing about, because they shape the code below.
///
/// Graph has no UIDs. Its message ids are opaque strings, so each message is
/// given a number the first time it is seen and [GraphIdMap] remembers which
/// is which. Numbers go up in the order messages are seen, the same rule IMAP
/// uses, which is what keeps the sync's arithmetic meaningful.
///
/// Graph has no IDLE. [awaitChanges] therefore waits out its timeout and
/// reports nothing happened, which the caller already treats as "time to sync
/// again" — so a Microsoft account polls where a Gmail one is pushed.
class GraphTransport implements ImapTransport, LooksOnce {
  GraphTransport({
    required this.accountId,
    required this.api,
    required this.idMap,
    WellKnownFolderStore? wellKnownFolders,
    DateTime Function()? clock,
    this.maxMimeBytes = GraphMailApi.maxPostedMimeBytes,
  })  : wellKnownFolders = wellKnownFolders ?? MemoryWellKnownFolderStore(),
        _clock = clock ?? DateTime.now;

  final String accountId;
  final GraphMailApi api;
  final GraphIdMap idMap;

  /// Which folder is the Inbox and the rest, as last asked; see
  /// [listFolders]. In memory unless the app passes the one it keeps.
  final WellKnownFolderStore wellKnownFolders;

  final DateTime Function() _clock;

  /// How long the answer to which folder is the Inbox is used before
  /// Microsoft is asked again.
  ///
  /// A day. The folders it names do not change in the ordinary run of
  /// things, and one that is deleted and made again is noticed at the very
  /// next listing whatever this says (see [listFolders]). What a day is for
  /// is a folder that was not there when asked and is now: an Archive or a
  /// Junk folder made later, which until then lists as an ordinary folder,
  /// still there and usable. Asking once a day is nothing against the
  /// hundreds of listings a day the five-minute checks make.
  ///
  /// The same day applies to Archive pointed at a different folder in
  /// Outlook: the old one is still in the walk, so for up to a day it keeps
  /// the Archive role and the new one lists as ordinary. Rare, and harmless
  /// while it lasts.
  ///
  /// On a shared mailbox it can last: an Archive pointed at a folder the
  /// delegate may not open is refused at every ask, and a name kept before
  /// and refused now keeps its folder while that folder is in the walk (see
  /// [listFolders]), so the old one stays Archive for good. That is the
  /// price of a refusal in passing not taking a shared mailbox's Inbox or
  /// Deleted Items away for a day.
  static const wellKnownKeptFor = Duration(days: 1);

  /// How old the answer can grow before a throttle met refreshing it is
  /// waited out after all, as with nothing kept. Not waiting is for a busy
  /// spell; a spell that runs for days would otherwise leave the answer
  /// never checked.
  static const wellKnownWaitedForAfter = Duration(days: 3);

  /// The largest message put in a folder in one request; see
  /// [appendMessage]. Lowered by tests, for the reason GraphSender gives
  /// for its own.
  final int maxMimeBytes;

  /// Folder path to Graph id, filled by [listFolders] and needed by every call
  /// that takes a path.
  Map<String, String> _folderIds = {};

  /// How many messages to pull per page. Graph's own maximum is 1000; 100
  /// keeps each response small enough that a slow connection makes progress
  /// rather than timing out on one enormous request.
  static const _pageSize = 100;

  /// How far back a range scan will page before giving up. A folder with
  /// 50,000 messages must not turn one sync into a walk of the entire
  /// mailbox. A cached window can still reach further back than this, and a
  /// scan that stops here says so: see [existingUids].
  static const _maxPages = 40;

  // --- folders ---------------------------------------------------------------

  /// The folder listing under way, and the [GraphMailApi.changeMark] it
  /// began at; see [listFolders].
  ({Future<List<RemoteFolder>> done, int from})? _walk;

  /// The listing to follow it, for asks it could not answer.
  Future<List<RemoteFolder>>? _nextWalk;

  /// When the last listing ended, and the change mark it began at; see
  /// [_folderId].
  ({DateTime at, int from})? _listed;

  /// How long a listing's word that a folder is not there is taken, with
  /// nothing changed since; see [_folderId].
  static const notThereFor = Duration(seconds: 30);

  /// Every folder, with its counts and role.
  ///
  /// One listing at a time. An ask while one is under way is given that
  /// one's answer, rather than a walk of its own beside it: Microsoft
  /// allows an app four requests at once on a mailbox, and on the day after
  /// 3.26.4 every request it turned away in an hour was this walk. As the
  /// app opened, the tree, the list on screen and the Inbox each walked the
  /// work mailbox at once, from a connection that did not yet know where
  /// any folder was; later, a refresh after a mark walked beside the
  /// minute's own.
  ///
  /// Not a listing begun before a change was sent ([GraphMailApi
  /// .changeMark]): its counts and folders may be from before the change,
  /// and the ask after a mark, a new folder or a rename is there to see it.
  /// That ask waits for the walk under way to end and then walks again,
  /// still one at a time, and any ask meanwhile shares the new walk. A walk
  /// that fails fails every ask that shared it, and the next ask walks
  /// afresh.
  @override
  Future<List<RemoteFolder>> listFolders() => _listing('asked');

  /// [listFolders], said in the log as for [why]. Each ask gets a list of
  /// its own, the one that began the walk too.
  Future<List<RemoteFolder>> _listing(String why) {
    if (_closed) return Future.error(_closedFailure);
    final next = _nextWalk;
    if (next != null) return _shared(next, why, 'one about to begin');
    final running = _walk;
    if (running == null) return _walkFor(why).then(List.of);
    if (running.from == api.changeMark) {
      return _shared(running.done, why, 'one under way');
    }
    late final Future<List<RemoteFolder>> after;
    after = running.done
        // Its failure is told to whoever asked for it.
        .then((_) {}, onError: (Object _) {})
        .then((_) {
      if (identical(_nextWalk, after)) _nextWalk = null;
      // Let go of while it waited: the account removed, or signed in
      // again. Walked on the closed connection, it opened another that was
      // never closed, and wrote the folder list of an account just removed
      // back into preferences.
      if (_closed) throw _closedFailure;
      return _walkFor('$why, after a change');
    });
    _nextWalk = after;
    return after.then(List.of);
  }

  /// A listing under way or about to begin ([which]), for one more ask.
  Future<List<RemoteFolder>> _shared(
    Future<List<RemoteFolder>> walk,
    String why,
    String which,
  ) {
    debugPrint('[myemail] folders listing shared ($why): $which');
    return walk.then(List.of);
  }

  /// Set by [close]; see [_listing].
  bool _closed = false;

  static const _closedFailure =
      ConnectionFailed('The connection to Microsoft was closed.');

  /// One walk of the folders, said in the log as for [why]: how many
  /// requests it took, and how long.
  Future<List<RemoteFolder>> _walkFor(String why) {
    final from = api.changeMark;
    final took = Stopwatch()..start();
    var requests = 0;
    late final Future<List<RemoteFolder>> done;
    done = _walkFolders(onRequest: () => requests++).then(
      (folders) {
        debugPrint('[myemail] folders listed ($why): $requests requests, '
            '${took.elapsedMilliseconds} ms');
        _listed = (at: _clock(), from: from);
        return folders;
      },
      onError: (Object e, StackTrace s) {
        debugPrint('[myemail] folders not listed ($why): ${e.runtimeType} '
            'after $requests requests, ${took.elapsedMilliseconds} ms');
        Error.throwWithStackTrace(e, s);
      },
    ).whenComplete(() {
      if (identical(_walk?.done, done)) _walk = null;
    });
    _walk = (done: done, from: from);
    return done;
  }

  Future<List<RemoteFolder>> _walkFolders({
    void Function()? onRequest,
  }) async {
    // The folders are walked every time: that gives the counts, and folders
    // made, renamed or moved. Which of them is the Inbox and the rest is
    // kept from the last time Microsoft was asked, and asked again only
    // when nothing is kept, the answer is a day old, or a folder it names
    // is no longer there. It was asked with every listing, which on a work
    // mailbox was the request Microsoft turned away most.
    final kept = wellKnownFolders.read(accountId);
    final now = _clock();
    final age = kept == null ? null : now.difference(kept.askedAt);
    // A date ahead of now is a clock that was wrong or has been put back,
    // and says nothing about how old the answer is.
    var why = kept == null
        ? 'none kept'
        : age!.isNegative || age > wellKnownKeptFor
            ? 'a day old'
            : null;

    // Only refreshing, with an answer from before to fall back on, a
    // throttle is not waited out: that answer is used at once, and a later
    // listing tries again. Waited out, every listing in a busy spell sat
    // through up to three waits of up to thirty seconds for an answer it
    // already had. Unless the answer is days old (see
    // [wellKnownWaitedForAfter]), or its date says nothing.
    var patient = kept == null ||
        age!.isNegative ||
        age > wellKnownWaitedForAfter;

    // Where the answer is already known to be needed, both at once: the
    // listing, and the answer to which of them is the Inbox. The lookup is
    // one request after another on Microsoft's side (see
    // GraphMailApi.wellKnownFolderIds), so the two together are two
    // requests on the mailbox, not seven.
    //
    // Started together but awaited one at a time, rather than with the record
    // form of wait. That wraps any failure in a ParallelWaitError, which would
    // replace the message this app wrote for the person — "sign in again", or
    // whatever Graph actually said — with wrapper text naming neither.
    final foldersRequest = api.listFolders(onRequest: onRequest);
    var wellKnownRequest =
        why == null ? null : api.wellKnownFolderIds(waitIfBusy: patient);
    // Registers a handler, so if the listing throws first and this one is
    // never awaited, its failure is not an unhandled asynchronous error.
    // Awaiting it below still surfaces the original.
    if (wellKnownRequest != null) {
      unawaited(wellKnownRequest.catchError(
          (_) => (ids: <String, String>{}, whole: false)));
    }

    final folders = await foldersRequest;
    final walked = {for (final f in folders) f.id};

    // The answer from before, as far as the walk still finds its folders,
    // and whether it can stand in for a new one: not if the Inbox it named
    // has gone, as a listing with no Inbox in it would be stored and read
    // as the truth. One that named none (a shared mailbox that will not
    // show its Inbox to a delegate) can: that was the answer.
    final before = {
      for (final MapEntry(:key, :value)
          in kept?.ids.entries ?? const <MapEntry<String, String>>[])
        if (walked.contains(value)) key: value,
    };
    final beforeWillDo = kept != null &&
        (!kept.ids.containsKey('inbox') || before.containsKey('inbox'));

    // A folder the kept answer names that the walk did not find: deleted and
    // made again under a new id, or the kept answer is simply wrong. Asked
    // now, after the walk, since only the walk could tell.
    if (wellKnownRequest == null &&
        kept!.ids.values.any((id) => !walked.contains(id))) {
      // Waited out: the answer kept is known to be wrong somewhere.
      why = 'a kept folder is gone';
      patient = true;
      wellKnownRequest = api.wellKnownFolderIds(waitIfBusy: patient);
    }

    Map<String, String> wellKnown;
    if (wellKnownRequest == null) {
      wellKnown = kept!.ids;
    } else {
      try {
        WellKnownAnswer asked;
        try {
          asked = await wellKnownRequest;
        } on Exception catch (e) {
          // Not waited out, and the answer from before will not do after
          // all, its Inbox gone from the walk: asked again, waiting this
          // time, as with nothing kept.
          if (patient || beforeWillDo || !serverOutOfReach(e)) rethrow;
          asked = await api.wellKnownFolderIds();
        }
        // Only what the walk found is kept. A name answered with a folder
        // the walk does not list (a hidden one) could never be matched to
        // a folder, and kept, it would read as "gone" at every listing
        // and be asked about every time.
        final ids = asked.ids;
        wellKnown = {
          for (final MapEntry(:key, :value) in ids.entries)
            if (walked.contains(value)) key: value,
          // A name kept before and refused now, its folder still in the
          // walk: the folder is there, so the refusal is more likely a
          // passing one than the folder no longer being what it was.
          // Kept, rather than Deleted Items or the Inbox going ordinary:
          // for a day on a shared mailbox, and on the own mailbox, whose
          // refusals are left out of an answer that is not kept, for as
          // long as the refusal lasts. With no Deleted Items, every delete
          // is for good. A folder that really stopped being one keeps its
          // place until it is deleted. Not where the new answer gives that
          // folder to another name: one folder, one role.
          for (final MapEntry(:key, :value)
              in kept?.ids.entries ?? const <MapEntry<String, String>>[])
            if (!ids.containsKey(key) &&
                !ids.containsValue(value) &&
                walked.contains(value))
              key: value,
        };
        debugPrint('[myemail] asked Microsoft which folders are the Inbox '
            'and the rest ($why): ${wellKnown.length} of '
            '${GraphMailApi.wellKnownNames.length} found'
            '${asked.whole ? '' : ', some refused, not kept'}');
        // Not whole: an own mailbox that refused one it must have, every
        // time it was asked. Used for this listing, as Microsoft said it,
        // and not kept, so the next listing asks again and a refusal is
        // never taken for a day's truth.
        if (asked.whole) {
          try {
            await wellKnownFolders.write(
                accountId, WellKnownFolders(wellKnown, now));
          } catch (e) {
            // Not kept is only asked again next time; the listing has its
            // answer either way.
            debugPrint('[myemail] could not keep which folder is the '
                'Inbox: ${e.runtimeType}');
          }
        }
      } on Exception catch (e) {
        // Busy, out of reach or timed out, with an answer from before that
        // will do: that answer, rather than a failed sync. Its date is left
        // as it was, so a later listing asks again. A refusal still
        // surfaces, and so does any failure with nothing kept.
        if (!beforeWillDo || !serverOutOfReach(e)) rethrow;
        debugPrint('[myemail] could not ask Microsoft which folder is the '
            'Inbox ($why); using the answer kept from before');
        wellKnown = before;
      }
    }
    final roles = {
      for (final entry in wellKnown.entries) entry.value: entry.key,
    };

    // Build the display path of each folder by walking up its parents. Graph
    // gives a parent id and a name; the app wants "Work/Invoices".
    final byId = {for (final f in folders) f.id: f};
    String pathOf(GraphFolder folder) {
      final parts = <String>[safePathSegment(folder.displayName)];
      var cursor = folder;
      // Bounded: a cycle in the parent chain would otherwise hang the sync.
      for (var depth = 0; depth < 16; depth++) {
        final parentId = cursor.parentId;
        if (parentId == null) break;
        final parent = byId[parentId];
        // The parent is not in the list when it is the mailbox root, which
        // Graph reports as a parent but never returns as a folder.
        if (parent == null) break;
        parts.insert(0, safePathSegment(parent.displayName));
        cursor = parent;
      }
      return parts.join('/');
    }

    final result = <RemoteFolder>[];
    final ids = <String, String>{};
    for (final folder in folders) {
      final path = pathOf(folder);
      ids[path] = folder.id;
      result.add(RemoteFolder(
        path: path,
        role: _roleFor(roles[folder.id]),
        unread: folder.unread,
        total: folder.total,
      ));
    }
    _folderIds = ids;
    return result;
  }

  static FolderRole _roleFor(String? wellKnownName) => switch (wellKnownName) {
        'inbox' => FolderRole.inbox,
        'drafts' => FolderRole.drafts,
        'sentitems' => FolderRole.sent,
        'deleteditems' => FolderRole.deleted,
        'junkemail' => FolderRole.junk,
        'archive' => FolderRole.archive,
        // recoverableitemsdeletions, outbox, conversationhistory and the rest
        // have no place in this app's tree and read as ordinary folders.
        _ => FolderRole.user,
      };

  @override
  Future<FolderStatus> selectFolder(String path) async {
    final folder = await api.folder(await _folderId(path));
    return FolderStatus(
      // Graph reissues a folder id when a folder is deleted and one of the
      // same name made again, so hashing the id gives exactly what
      // UIDVALIDITY is for: the number changes, and the cache for that folder
      // is thrown away rather than being matched against a different folder's
      // messages.
      uidValidity: folder.id.hashCode & 0x7fffffff,
      exists: folder.total,
      uidNext: await idMap.highestUid(accountId, path) + 1,
      // No CONDSTORE equivalent, so callers fetch flags for the whole range
      // rather than only what changed.
      highestModSeq: null,
    );
  }

  @override
  Future<void> createFolder(String path) async {
    final cut = path.lastIndexOf('/');
    final name = cut < 0 ? path : path.substring(cut + 1);
    final parent = cut < 0 ? null : await _folderId(path.substring(0, cut));
    // The path has a stand-in for each slash in a name; Graph gets the name.
    final created = await api.createFolder(
      displayName: nameFromPathSegment(name),
      parentId: parent,
    );
    _folderIds[path] = created.id;
  }

  @override
  Future<void> renameFolder(String oldPath, String newPath) async {
    final id = await _folderId(oldPath);
    final oldCut = oldPath.lastIndexOf('/');
    final newCut = newPath.lastIndexOf('/');
    final oldParent = oldCut < 0 ? null : oldPath.substring(0, oldCut);
    final newParent = newCut < 0 ? null : newPath.substring(0, newCut);
    final newName = newCut < 0 ? newPath : newPath.substring(newCut + 1);

    // Graph splits what IMAP does with one RENAME: changing the name and
    // changing the parent are different calls, and a drag in the tree can do
    // both at once.
    if (oldParent != newParent) {
      await api.moveFolder(
        id,
        newParent == null ? 'msgfolderroot' : await _folderId(newParent),
      );
    }
    if (oldPath.substring(oldCut + 1) != newName) {
      // The name, not the path segment: sending the stand-in saved "AP/AR"
      // as a look-alike that nothing on the web matched.
      await api.renameFolder(id, nameFromPathSegment(newName));
    }
    // The folder and everything under it now live at the new path. Graph
    // keeps every id, so the ids and the numbering move with them; the
    // engine moves the cached rows the same way.
    _folderIds = {
      for (final e in _folderIds.entries)
        if (e.key == oldPath)
          newPath: e.value
        else if (e.key.startsWith('$oldPath/'))
          '$newPath${e.key.substring(oldPath.length)}': e.value
        else
          e.key: e.value,
    };
    await idMap.renameFolder(accountId, oldPath, newPath);
  }

  @override
  bool get deleteTakesSubfolders => true;

  @override
  Future<void> deleteFolder(String path) async {
    await api.deleteFolder(await _folderId(path));
    _folderIds.remove(path);
    await idMap.forgetFolder(accountId, path);
  }

  // --- reading ---------------------------------------------------------------

  @override
  Future<List<RemoteHeader>> fetchHeadersBySequence(
    String path,
    int start,
    int end,
  ) async {
    // IMAP sequence numbers run oldest first from 1. Graph pages newest
    // first, so the window has to be measured from the other end.
    final folder = await api.folder(await _folderId(path));
    final total = folder.total;
    if (total == 0 || start > end) return const [];

    final from = start.clamp(1, total);
    final to = end.clamp(1, total);
    final skip = total - to;
    final top = to - from + 1;
    if (top <= 0) return const [];

    final messages = await api.messages(
      folder.id,
      skip: skip < 0 ? 0 : skip,
      top: top,
    );
    // Back into oldest-first order, which is what the caller expects.
    return _headers(path, messages.reversed.toList());
  }

  @override
  Future<List<RemoteHeader>> fetchHeadersFromUid(
    String path,
    int fromUid, {
    DateTime? windowStart,
  }) async {
    final scan = await _scanBack(
      path,
      downToUid: fromUid,
      downToDate: windowStart,
    );
    return _freshIn(path, scan, fromUid, windowStart);
  }

  /// [fetchHeadersFromUid]'s answer, from [scan].
  ///
  /// Everything numbered at or above fromUid: mail that arrived since the
  /// last sync, and mail moved in, which keeps its old date but gets a new
  /// number. The scan reaches back to windowStart to find the second kind,
  /// which can sit anywhere in date order.
  Future<List<RemoteHeader>> _freshIn(
    String path,
    _Scan scan,
    int fromUid,
    DateTime? windowStart,
  ) =>
      _headers(
        path,
        [
          for (final m in scan.reversed)
            if ((scan.uids[m.id] ?? 0) >= fromUid &&
                // The last page of the scan reaches past the window, and
                // mail down there, numbered on the way past, is older mail
                // for paging to bring in, not new mail. Returned here it
                // would stretch the window by a page on every sync.
                (windowStart == null || !m.received.isBefore(windowStart)))
              m,
        ],
      );

  /// One scan for the three a sync asks one after another: see
  /// [LooksOnce]. Back as far as the deeper of the two numbers, where no
  /// date is given to stop at.
  @override
  Future<FolderLook> lookOnce(
    String path, {
    required int newFrom,
    required int fromUid,
    required int toUid,
    DateTime? windowStart,
  }) async {
    final scan = await _scanBack(
      path,
      downToUid: newFrom < fromUid ? newFrom : fromUid,
      downToDate: windowStart,
    );
    return (
      fresh: await _freshIn(path, scan, newFrom, windowStart),
      flags: _flagsIn(path, scan, fromUid, toUid),
      existing: _stillIn(scan, fromUid, toUid),
    );
  }

  @override
  Future<List<RemoteFlags>> fetchFlags(
    String path,
    int fromUid,
    int toUid, {
    int? changedSinceModSeq,
    DateTime? windowStart,
  }) async {
    // changedSinceModSeq is ignored: Graph has no CONDSTORE, so this reports
    // the whole range and the caller compares.
    final scan = await _scanBack(
      path,
      downToUid: fromUid,
      downToDate: windowStart,
    );
    return _flagsIn(path, scan, fromUid, toUid);
  }

  /// [fetchFlags]'s answer, from [scan].
  List<RemoteFlags> _flagsIn(String path, _Scan scan, int fromUid, int toUid) {
    // The rows with a last verb or an icon, as Graph sent them, for the
    // log: an arrow that fails to appear is either not on the server or not
    // read, and this tells the two apart.
    final marked = [
      for (final m in scan.messages)
        if (m.lastVerb != null || m.iconIndex != null) m,
    ];
    debugPrint('[myemail] verbs $path: ${scan.messages.length} rows, marked '
        '${[for (final m in marked.take(24)) '${scan.uids[m.id]}=${m.lastVerb}/${m.iconIndex}'].join(' ')}');
    return [
      for (final m in scan.messages)
        if (_inRange(scan.uids[m.id], fromUid, toUid))
          RemoteFlags(
            uid: scan.uids[m.id]!,
            isRead: m.isRead,
            isFlagged: m.isFlagged,
            isAnswered: _answered(m),
            isForwarded: _forwarded(m),
            // So mail already on the phone gets its size at the next sync,
            // not only mail that arrives from now on. Unknown stays unknown
            // rather than wiping a size already had.
            sizeBytes: m.sizeBytes,
            importance: m.importance,
          ),
    ];
  }

  /// Exchange's last verb as the two marks, and where it has none, the
  /// icon: Outlook on a desktop draws its own arrow from the icon and, for a
  /// forward made there, set the icon and not the verb on the server. A
  /// reply to all is a reply.
  static bool _answered(GraphMessage m) => switch (m.lastVerb) {
        GraphMailApi.verbReply || GraphMailApi.verbReplyAll => true,
        GraphMailApi.verbForward => false,
        _ => m.iconIndex == GraphMailApi.iconReplied,
      };

  static bool _forwarded(GraphMessage m) => switch (m.lastVerb) {
        GraphMailApi.verbForward => true,
        GraphMailApi.verbReply || GraphMailApi.verbReplyAll => false,
        _ => m.iconIndex == GraphMailApi.iconForwarded,
      };

  @override
  bool get canRefreshHeaders => true;

  @override
  Future<List<RemoteHeader>> refreshHeaders(
    String path,
    int fromUid,
    int toUid, {
    DateTime? windowStart,
  }) async {
    final scan = await _scanBack(
      path,
      downToUid: fromUid,
      downToDate: windowStart,
    );
    return _headers(path, [
      for (final m in scan.messages)
        if (_inRange(scan.uids[m.id], fromUid, toUid)) m,
    ]);
  }

  @override
  Future<Set<int>?> existingUids(
    String path,
    int fromUid,
    int toUid, {
    DateTime? windowStart,
  }) async {
    final scan = await _scanBack(
      path,
      downToUid: fromUid,
      downToDate: windowStart,
    );
    return _stillIn(scan, fromUid, toUid);
  }

  /// [existingUids]'s answer, from [scan].
  static Set<int>? _stillIn(_Scan scan, int fromUid, int toUid) {
    // Out of pages before the bottom of the window: the messages below the
    // last page were never seen, and nothing here tells them apart from
    // mail that has gone. Listing only what was seen had the sync drop
    // every cached row down there, and paging fetch them all again for
    // the next sync to drop.
    if (!scan.complete) return null;
    return {
      for (final m in scan.messages)
        if (_inRange(scan.uids[m.id], fromUid, toUid)) scan.uids[m.id]!,
    };
  }

  @override
  bool get readsBackByDate => true;

  static bool _inRange(int? uid, int from, int to) =>
      uid != null && uid >= from && uid <= to;

  @override
  Future<MailBody> fetchBody(String path, int uid) async {
    final remoteId = await _remoteId(path, uid);
    final body = await api.body(remoteId);
    if (body == null) {
      throw const ConnectionFailed('That message is no longer on the server.');
    }
    // The invitation is not in the body Graph hands over; it is in the
    // message's MIME, the way it was sent. Only fetched for event messages:
    // the whole message can be tens of megabytes, and downloading it to look
    // for a part that is almost never there would make every message slow.
    //
    // A download that could not be had for the moment leaves the words to
    // read and says the invitation is still to come, so the body is not
    // cached and the next open asks again (see [MailBody.calendarPending]).
    // Swallowed, the message was cached as one with no invitation, and its
    // card never came back; thrown, a meeting request with a large deck
    // attached could not be read at all on a weak signal. MIME Microsoft
    // refuses, or that will not parse, leaves the message to read without
    // one.
    String? calendar;
    var pending = false;
    if (body.isEventMessage) {
      try {
        calendar = calendarPartOf(
          em.MimeMessage.parseFromData(await api.mimeBytes(remoteId)),
        );
      } on GraphUnavailable {
        pending = true;
      } catch (_) {
        calendar = null;
      }
    }
    // A meeting the mail system never typed as one: an invitation attached
    // to an ordinary message, which is how a booking made outside Exchange
    // arrives. The list of what is attached is one small request and the
    // reading pane asks for it anyway; only the invitation itself is
    // downloaded, and only when there is one.
    if (calendar == null && !pending && body.hasAttachments) {
      try {
        calendar = await _calendarFileOn(remoteId);
      } on GraphUnavailable {
        pending = true;
      }
    }
    // Graph sends one form of the body, and for work mail it is HTML. The
    // text is what the cache makes the list's second line from and what a
    // meeting made from the message takes for notes, so it is the HTML read
    // as text, as it is for a Gmail message with no text part. Left empty,
    // it wiped the preview Graph had sent with the row.
    final html = body.html;
    return MailBody(
      text: body.text ?? (html != null ? htmlToText(html) : ''),
      html: html,
      calendar: calendar,
      calendarPending: pending,
    );
  }

  /// The invitation attached to a message, if one of its files is an
  /// `.ics`. Silent about a refusal: a message that will not give up its
  /// attachments still has a body worth showing. Not about Microsoft being
  /// out of reach for the moment, which would otherwise be cached as a
  /// message with no invitation; see [fetchBody].
  Future<String?> _calendarFileOn(String remoteId) async {
    try {
      for (final file in await api.attachments(remoteId)) {
        if (!isCalendarFile(file.mimeType, file.name)) continue;
        // An invitation is a few kilobytes of text. Something named .ics
        // and the size of a video is not one, and is not worth the wait.
        if (file.sizeBytes > 1024 * 1024) continue;
        final bytes = await api.attachmentBytes(remoteId, file.id);
        final text = utf8.decode(bytes, allowMalformed: true);
        if (text.trim().isNotEmpty) return text;
      }
    } on GraphUnavailable {
      rethrow;
    } catch (_) {
      // No invitation, then.
    }
    return null;
  }

  @override
  Future<bool> respondToInvite(
    String path,
    int uid,
    InviteResponse response, {
    String? iCalUid,
    String note = '',
    bool send = true,
    TimeSpan? proposal,
  }) async =>
      api.respondToInvite(
        await _remoteId(path, uid),
        response,
        iCalUid: iCalUid,
        note: note,
        send: send,
        proposal: proposal,
      );

  /// See [GraphMailApi.mailTips].
  Future<List<MailTip>> mailTips(List<String> emails) => api.mailTips(emails);

  @override
  Future<String?> linkedEventId(String path, int uid) async {
    try {
      return await api.linkedEventId(await _remoteId(path, uid));
    } catch (e) {
      // A message no longer here, or no connection: the calendar is still
      // asked by the invitation's UID.
      debugPrint('[myemail] could not follow a meeting message to its event: '
          '$e');
      return null;
    }
  }

  /// The conversation index of a message in [path], for a reply to it to
  /// carry on its thread (see `replyThreadIndex`). Null where it has none.
  Future<String?> conversationIndexOf(String path, int uid) async =>
      api.conversationIndex(await _remoteId(path, uid));

  @override
  Future<List<MailAttachment>> listAttachments(String path, int uid) async {
    final remoteId = await _remoteId(path, uid);
    final listed = await api.attachments(remoteId);
    final items = listed.where((a) => a.isItem).length;
    if (items > 0) {
      debugPrint('[myemail] attachments: $items of ${listed.length} are '
          'Outlook items, shown as attached emails');
    }
    // Asked only of what the body could show: a part marked inline, or a
    // picture. A file nobody draws needs no second request.
    final contentIds = await Future.wait([
      for (final a in listed)
        a.isInline || a.mimeType.toLowerCase().startsWith('image/')
            ? api.contentIdOf(remoteId, a.id, sizeBytes: a.sizeBytes)
            : Future<String?>.value(),
    ]);
    return [
      for (final (i, a) in listed.indexed)
        if (a.isItem)
          attachedItem(a)
        else
          MailAttachment(
            id: a.id,
            name: safeFileName(a.name),
            mimeType: a.mimeType,
            sizeBytes: a.sizeBytes,
            isInline: a.isInline,
            contentId: contentIds[i],
          ),
    ];
  }

  @override
  Future<Map<String, String>> headerValues(
    String path,
    int uid,
    List<String> names,
  ) async {
    if (names.isEmpty) return const {};
    final wanted = {for (final n in names) n.toLowerCase()};
    final found = <String, String>{};
    for (final h in await api.internetHeaders(await _remoteId(path, uid))) {
      final name = h.name.toLowerCase();
      if (wanted.contains(name) && h.value.trim().isNotEmpty) {
        found.putIfAbsent(name, () => h.value.trim());
      }
    }
    return found;
  }

  /// Exchange keeps no such mark where Graph can set it.
  @override
  Future<void> markReceiptAnswered(String path, int uid) async {}

  /// Graph sends the importance with every row and with the flags, so this
  /// is asked only of rows the scans have not reached.
  @override
  Future<Map<int, Importance>> importanceOf(String path, List<int> uids) async {
    if (uids.isEmpty) return const {};
    final remoteIds = await idMap.remoteIdsFor(accountId, path, uids);
    final byRemote = {
      for (final uid in uids)
        if (remoteIds[uid] case final id? when id.isNotEmpty) id: uid,
    };
    final rated = await api.importanceOf(byRemote.keys.toList());
    return {
      for (final MapEntry(key: id, value: importance) in rated.entries)
        byRemote[id]!: importance,
    };
  }

  /// Twenty messages to a request; see [GraphMailApi.attachmentsOf].
  /// Named as [listAttachments] names them, so a name tapped on a row is
  /// the file of that name on the message.
  @override
  Future<Map<int, List<String>>> attachmentNames(
    String path,
    List<int> uids,
  ) async {
    if (uids.isEmpty) return const {};
    final remoteIds = await idMap.remoteIdsFor(accountId, path, uids);
    final byRemote = {
      for (final uid in uids)
        if (remoteIds[uid] case final id? when id.isNotEmpty) id: uid,
    };
    final listed = await api.attachmentsOf(byRemote.keys.toList());
    return {
      for (final MapEntry(key: id, value: files) in listed.entries)
        byRemote[id]!: [
          for (final a in files)
            if (!a.isInline) a.isItem ? attachedItem(a).name : safeFileName(a.name),
        ],
    };
  }

  @override
  Future<Uint8List> fetchAttachment(
    String path,
    int uid,
    String attachmentId,
  ) async =>
      api.attachmentBytes(await _remoteId(path, uid), attachmentId);

  @override
  Future<String> fetchRaw(String path, int uid) async =>
      api.mime(await _remoteId(path, uid));

  @override
  Future<List<int>> searchUids(
    String path,
    String query, {
    int limit = 100,
    SearchField field = SearchField.all,
    bool unlabelledOnly = false,
  }) async {
    final found = await api.search(
      await _folderId(path),
      query,
      top: limit,
      field: field,
    );
    final uids = await idMap.uidsFor(
      accountId,
      path,
      [for (final m in found.reversed) m.id],
    );
    // Newest first, which is the order a search result is read in.
    return [
      for (final m in found)
        if (uids.containsKey(m.id)) uids[m.id]!,
    ];
  }

  /// The search's answer carries every field of a header already. Kept to
  /// the numbers, each hit nobody had cached was asked for again, one GET
  /// after another: a folder of a hundred old hits took a hundred round
  /// trips, and the whole search waited for it.
  @override
  Future<List<SearchHit>> searchHits(
    String path,
    String query, {
    int limit = 100,
    SearchField field = SearchField.all,
    bool unlabelledOnly = false,
  }) async {
    final found = await api.search(
      await _folderId(path),
      query,
      top: limit,
      field: field,
    );
    // Numbered oldest first, as searchUids numbers them, and handed back
    // newest first.
    final headers = await _headers(path, found.reversed.toList());
    return [for (final h in headers.reversed) (uid: h.uid, header: h)];
  }

  /// With each hit's header, as [searchHits] has them: Graph answers with
  /// the messages themselves.
  @override
  Future<List<SearchHit>> filterHits(
    String path,
    MessageFilter filter, {
    required String ownAddress,
    int limit = 100,
  }) async {
    final found = await api.filtered(
      await _folderId(path),
      filter,
      ownAddress: ownAddress,
      top: limit,
    );
    // Numbered oldest first, as a search numbers them, and handed back
    // newest first.
    final headers = await _headers(path, found.reversed.toList());
    return [for (final h in headers.reversed) (uid: h.uid, header: h)];
  }

  @override
  Future<List<RemoteHeader>> fetchHeadersByUids(
    String path,
    List<int> uids,
  ) async {
    final remoteIds = await idMap.remoteIdsFor(accountId, path, uids);
    final messages = <GraphMessage>[];
    for (final uid in uids) {
      final id = remoteIds[uid];
      if (id == null) continue;
      final message = await api.message(id);
      // Gone since the search that found it. Skipping leaves it out of the
      // results rather than failing the whole search.
      if (message != null) messages.add(message);
    }
    return _headers(path, messages);
  }

  /// Graph has no cheaper way to ask a message's flags than for the
  /// message, so this is [fetchHeadersByUids]'s answer. Nothing asks it of
  /// Graph: Flagged gets the headers with its hits there.
  @override
  Future<List<RemoteFlags>> fetchFlagsByUids(
    String path,
    List<int> uids,
  ) async =>
      [
        for (final h in await fetchHeadersByUids(path, uids))
          RemoteFlags(
            uid: h.uid,
            isRead: h.isRead,
            isFlagged: h.isFlagged,
            isAnswered: h.isAnswered,
            isForwarded: h.isForwarded,
          ),
      ];

  /// The most pages of [limit] hits [searchHitsEverywhere] reads.
  static const searchPages = 5;

  /// A search of the whole mailbox, each hit with the folder it is in, as
  /// [searchHits] answers for one folder: see
  /// [GraphMailApi.searchEverywhere]. Only the hits in [paths], up to
  /// [limit] of them, read a page at a time until there are that many or
  /// the hits run out, [searchPages] at most. Hits elsewhere count towards
  /// what Microsoft sends: Deleted Items, where Exchange puts accepted
  /// invitations and answers to meetings, could fill a page, and a search
  /// that stopped there showed little or nothing from the Inbox. They are
  /// not numbered, as no list shows them. Not part of [ImapTransport]: over
  /// IMAP each folder is asked on its own.
  Future<List<({String path, SearchHit hit})>> searchHitsEverywhere(
    String query, {
    required Set<String> paths,
    int limit = 100,
    SearchField field = SearchField.all,
  }) async {
    if (_folderIds.isEmpty) await _listing('folder ids');
    final pathOf = {
      for (final MapEntry(:key, :value) in _folderIds.entries) value: key,
    };
    final byPath = <String, List<GraphMessage>>{};
    var kept = 0;
    Uri? next;
    for (var page = 0; page < searchPages && kept < limit; page++) {
      final found = await api.searchEverywhere(query,
          top: limit, field: field, next: next);
      for (final m in found.messages) {
        final path = pathOf[m.parentFolderId];
        if (path == null || !paths.contains(path) || kept >= limit) continue;
        (byPath[path] ??= []).add(m);
        kept++;
      }
      next = found.next;
      if (next == null) break;
    }
    final hits = <({String path, SearchHit hit})>[];
    for (final MapEntry(key: path, value: messages) in byPath.entries) {
      // Numbered oldest first, as a search of the folder numbers them, and
      // handed back newest first.
      final headers = await _headers(path, messages.reversed.toList());
      for (final h in headers.reversed) {
        hits.add((path: path, hit: (uid: h.uid, header: h)));
      }
    }
    return hits;
  }

  /// The messages in [path] that carry one of [messageIds], numbered as a
  /// sync numbers them, each asked for by its Message-ID.
  ///
  /// For mail moved in, which keeps the date it came with: a sync looks
  /// back only as far as the rows already cached (see
  /// [fetchHeadersFromUid]), and one older than all of them is not found
  /// until a list is scrolled down to its date. Not part of
  /// [ImapTransport]: an IMAP sync finds all mail moved in, whatever its
  /// date.
  Future<List<RemoteHeader>> headersWithMessageIds(
    String path,
    Iterable<String> messageIds,
  ) async {
    final folderId = await _folderId(path);
    final found = <GraphMessage>[];
    for (final id in messageIds) {
      found.addAll(await api.withMessageId(folderId, id));
    }
    return _headers(path, found);
  }

  @override
  Future<List<int>> uidsWithMessageId(String path, String messageId) async {
    final found = await headersWithMessageIds(path, [_bracketed(messageId)]);
    return [for (final h in found) h.uid];
  }

  /// Where the messages carrying [messageId] (without its angle brackets)
  /// are, by folder and number, wherever they are filed: see
  /// [GraphMailApi.withMessageIdEverywhere]. Not part of [ImapTransport]:
  /// over IMAP each folder is asked on its own.
  Future<List<({String path, int uid})>> whereMessageId(
    String messageId,
  ) async {
    final found = await api.withMessageIdEverywhere(_bracketed(messageId));
    if (found.isEmpty) return const [];
    if (_folderIds.isEmpty) await _listing('folder ids');
    final paths = {
      for (final MapEntry(:key, :value) in _folderIds.entries) value: key,
    };
    return [
      for (final m in found)
        if (paths[m.parentFolderId] case final path?)
          for (final h in await _headers(path, [m])) (path: path, uid: h.uid),
    ];
  }

  /// A Message-ID as Exchange holds it, in its angle brackets.
  static String _bracketed(String messageId) =>
      messageId.startsWith('<') ? messageId : '<$messageId>';

  /// Every flagged message in the mailbox as search hits, by the folder
  /// each is in, with the day its flag is due: see
  /// [GraphMailApi.flaggedEverywhere]. Not part of [ImapTransport]: over
  /// IMAP each folder is asked on its own.
  Future<List<({String path, SearchHit hit, DateTime? due})>> flaggedHits({
    int limit = 100,
  }) async {
    final found = await api.flaggedEverywhere(top: limit);
    if (found.isEmpty) return const [];
    if (_folderIds.isEmpty) await _listing('folder ids');
    final paths = {
      for (final MapEntry(:key, :value) in _folderIds.entries) value: key,
    };
    final byPath = <String, List<GraphMessage>>{};
    for (final m in found) {
      final path = paths[m.parentFolderId];
      if (path != null) (byPath[path] ??= []).add(m);
    }
    final hits = <({String path, SearchHit hit, DateTime? due})>[];
    for (final MapEntry(key: path, value: messages) in byPath.entries) {
      // Numbered oldest first, as a search numbers them.
      final oldestFirst = messages.reversed.toList();
      final headers = await _headers(path, oldestFirst);
      final due = {for (final m in oldestFirst) m.id: m.flagDue};
      final ids = await idMap.remoteIdsFor(
          accountId, path, [for (final h in headers) h.uid]);
      for (final h in headers.reversed) {
        hits.add((
          path: path,
          hit: (uid: h.uid, header: h),
          due: due[ids[h.uid]],
        ));
      }
    }
    return hits;
  }

  // --- recover deleted items -------------------------------------------------

  /// Mail emptied out of Deleted Items: see [GraphMailApi.recoverable].
  /// Not part of [ImapTransport]: only Exchange keeps it.
  Future<List<RecoverableMessage>> recoverable({
    int skip = 0,
    int top = 50,
    String query = '',
  }) async {
    final found = await api.recoverable(skip: skip, top: top, query: query);
    return [
      for (final (:message, :deletedOn) in found)
        RecoverableMessage(
          id: message.id,
          subject: message.subject,
          from: MailAddress(email: message.fromEmail, name: message.fromName),
          received: message.received.toLocal(),
          deletedOn: deletedOn,
          preview: message.preview,
          hasAttachments: message.hasAttachments,
        ),
    ];
  }

  /// Back into the Inbox; answers how many went.
  Future<int> recover(List<String> ids) async =>
      (await api.recover(ids)).length;

  // --- writing ---------------------------------------------------------------

  @override
  Future<void> storeFlag(
    String path, {
    required List<int> uids,
    required MessageFlag flag,
    required bool set,
  }) async {
    final remoteIds = await idMap.remoteIdsFor(accountId, path, uids);
    final failures = await _applyFlag(
      [for (final uid in uids) ?remoteIds[uid]],
      flag,
      set,
    );
    if (failures.isEmpty) return;
    // Which went is said, so a selection marked part way keeps on screen
    // the part that was.
    final stored = [
      for (final uid in uids)
        if (!failures.containsKey(remoteIds[uid])) uid,
    ];
    if (stored.isEmpty) throw failures.values.first;
    throw FlaggedInPart(stored: stored, cause: failures.values.first);
  }

  /// Outlook's Follow Up on [uids]: see [MailEngine.setFollowUp]. A flag
  /// with no date is taken off and put back, which is what clears a day set
  /// before: Graph is not known to take a null in its place. Fails as
  /// [storeFlag] does.
  Future<void> storeFollowUp(
    String path, {
    required List<int> uids,
    DateTime? due,
    bool complete = false,
  }) async {
    final remoteIds = await idMap.remoteIdsFor(accountId, path, uids);
    final ids = [for (final uid in uids) ?remoteIds[uid]];
    final noDate = due == null && !complete;
    final failures = noDate
        ? await _applyFlag(ids, MessageFlag.flagged, false)
        : <String, Exception>{};
    final answers = await api.batch([
      for (final id in ids)
        if (!failures.containsKey(id))
          noDate
              ? GraphRequest.flagged(id, true)
              : GraphRequest.followUp(id, due: due, complete: complete),
    ]);
    final asked = [
      for (final id in ids)
        if (!failures.containsKey(id)) id,
    ];
    for (final (i, id) in asked.indexed) {
      final failure = answers[i].failure;
      if (failure != null) failures[id] = failure;
    }
    if (failures.isEmpty) return;
    final stored = [
      for (final uid in uids)
        if (!failures.containsKey(remoteIds[uid])) uid,
    ];
    if (stored.isEmpty) throw failures.values.first;
    throw FlaggedInPart(stored: stored, cause: failures.values.first);
  }

  @override
  Future<void> storeFlagOnAll(
    String path, {
    required MessageFlag flag,
    required bool set,
  }) async {
    final folderId = await _folderId(path);
    if (flag == MessageFlag.deleted && set) {
      return _deleteAll(folderId);
    }
    if (flag == MessageFlag.seen && set) {
      return _markAllRead(folderId);
    }
    // Any other mark on a whole folder, which the app does not ask for, is
    // paged through. Holding the folder in memory first buys nothing.
    for (var page = 0; page < _maxPages; page++) {
      final messages = await api.messages(
        folderId,
        skip: page * _pageSize,
        top: _pageSize,
      );
      if (messages.isEmpty) return;
      final failures = await _applyFlag(
        [
          for (final m in messages)
            // Already in the wanted state, and left alone.
            if (!(flag == MessageFlag.seen && m.isRead == set) &&
                !(flag == MessageFlag.flagged && m.isFlagged == set))
              m.id,
        ],
        flag,
        set,
      );
      if (failures.isNotEmpty) throw failures.values.first;
      if (messages.length < _pageSize) return;
    }
  }

  /// Mark a folder read: what is unread, from the top, until nothing is.
  ///
  /// Asked for by what is unread, not paged through by offset. That looked
  /// at the newest 4,000 and stopped without a word, so older unread mail
  /// in a folder a rule fills stayed unread and its badge stayed up; and
  /// it listed every message to find the few unread. What is read already
  /// is not listed, so a second Mark all read writes nothing. Each page
  /// marked drops out of the next listing, as an emptied one does in
  /// [_deleteAll], and the marks go twenty to a request.
  Future<void> _markAllRead(String folderId) async {
    final tried = <String>{};
    while (true) {
      final unread = await api.unreadMessages(folderId, top: _pageSize);
      if (unread.isEmpty) return;
      final fresh = [
        for (final m in unread)
          if (tried.add(m.id)) m.id,
      ];
      if (fresh.isEmpty) {
        // Marked, and still unread. Going round again would never end.
        throw const ConnectionFailed(
          'Microsoft would not mark some of the messages in that folder read.',
        );
      }
      final answers = await api.batch([
        for (final id in fresh) GraphRequest.read(id, true),
      ]);
      for (final (json: _, :failure) in answers) {
        // Gone since the page was listed: nothing left to mark.
        if (failure == null || failure is GraphNotFound) continue;
        throw failure;
      }
    }
  }

  /// Empty a folder: delete from the top of it until nothing is left.
  ///
  /// Not page by page with an offset. Each page deleted moves the rest up
  /// by a page, so the offset of the next one stepped over a page nobody
  /// had deleted: emptying 250 messages left 100 behind, while the app
  /// showed the folder empty until the next sync brought them back.
  Future<void> _deleteAll(String folderId) async {
    final tried = <String>{};
    while (true) {
      final messages = await api.messages(folderId, top: _pageSize);
      final fresh = [
        for (final m in messages)
          if (tried.add(m.id)) m,
      ];
      if (messages.isEmpty) return;
      if (fresh.isEmpty) {
        // Deleted, and still there. Going round again would never end.
        throw const ConnectionFailed(
          'Microsoft would not delete some of the messages in that folder.',
        );
      }
      final answers = await api.batch([
        for (final m in fresh) GraphRequest.delete(m.id),
      ]);
      for (final (json: _, :failure) in answers) {
        // Gone since the page was listed (Outlook, a rule, another
        // device): the delete asked for has already happened.
        if (failure == null || failure is GraphNotFound) continue;
        throw failure;
      }
    }
  }

  /// Set or clear [flag] on each of [remoteIds], twenty to a request (see
  /// [GraphMailApi.batch]), and answer with the ones that failed and why,
  /// in the order asked, once every one has been tried.
  Future<Map<String, Exception>> _applyFlag(
    List<String> remoteIds,
    MessageFlag flag,
    bool set,
  ) async {
    final asked = [
      for (final id in remoteIds)
        if (_flagRequest(id, flag, set) case final request?) (id, request),
    ];
    final answers = await api.batch([for (final (_, r) in asked) r]);
    final failures = <String, Exception>{};
    for (final (i, (id, _)) in asked.indexed) {
      final failure = answers[i].failure;
      if (failure == null) continue;
      // A delete of mail already gone has nothing left to do. Anything
      // else on a message that is not there is still a failure.
      if (failure is GraphNotFound &&
          flag == MessageFlag.deleted &&
          set &&
          await api.message(id) == null) {
        continue;
      }
      failures[id] = failure;
    }
    return failures;
  }

  /// What sets or clears [flag] on one message, or null where there is
  /// nothing to do.
  static GraphRequest? _flagRequest(
    String remoteId,
    MessageFlag flag,
    bool set,
  ) =>
      switch (flag) {
        MessageFlag.seen => GraphRequest.read(remoteId, set),
        MessageFlag.flagged => GraphRequest.flagged(remoteId, set),
        // Graph has no \Deleted to set and later expunge: deleting is a
        // single call, and it moves the message to Deleted Items exactly as
        // Outlook does. Unsetting is meaningless, so it does nothing rather
        // than pretending to undelete.
        MessageFlag.deleted => set ? GraphRequest.delete(remoteId) : null,
        // Exchange has no flag for either. It keeps what was last done to a
        // message, so setting one writes that, and there is nothing to
        // clear.
        MessageFlag.answered || MessageFlag.forwarded => set
            ? GraphRequest.lastVerb(
                remoteId,
                flag == MessageFlag.forwarded
                    ? GraphMailApi.verbForward
                    : GraphMailApi.verbReply,
                at: DateTime.now(),
              )
            : null,
      };

  /// A reply to all is a verb of its own on Exchange.
  @override
  Future<void> markAnswered(String path, int uid, {bool toAll = false}) async =>
      api.setLastVerb(
        await _remoteId(path, uid),
        toAll ? GraphMailApi.verbReplyAll : GraphMailApi.verbReply,
        at: DateTime.now(),
      );

  @override
  Future<void> markForwarded(String path, int uid) async => api.setLastVerb(
        await _remoteId(path, uid),
        GraphMailApi.verbForward,
        at: DateTime.now(),
      );

  /// One last verb per message, so a forward replaces the reply before it.
  @override
  bool get keepsBothMarks => false;

  /// Not asked of Microsoft: only Gmail's All Mail needs a copy in place of
  /// a move, and Exchange has no folder like it.
  @override
  Future<List<int>?> copyMessages(
    String fromPath,
    List<int> uids,
    String toPath,
  ) =>
      throw UnsupportedError('Copying is only needed for Gmail.');

  @override
  Future<List<int>?> moveMessages(
    String fromPath,
    List<int> uids,
    String toPath,
  ) async {
    final destination = await _folderId(toPath);
    final remoteIds = await idMap.remoteIdsFor(accountId, fromPath, uids);
    final asked = [
      for (final uid in uids)
        if (remoteIds[uid] != null) uid,
    ];

    // Twenty to a request; see GraphMailApi.batch.
    final answers = await api.batch([
      for (final uid in asked) GraphRequest.move(remoteIds[uid]!, destination),
    ]);

    final movedIds = <String>[];
    final moved = <int>[];
    Object? failure;
    for (final (i, uid) in asked.indexed) {
      final (:json, failure: refused) = answers[i];
      if (refused == null) {
        moved.add(uid);
        // Graph reissues the id on a move, and the old one stops resolving
        // at once. Taking the new one is what lets the destination folder
        // be numbered without a resync.
        final newId = json['id'];
        if (newId is String && newId.isNotEmpty) movedIds.add(newId);
        continue;
      }
      if (refused is GraphNotFound && failure == null) {
        // Deleted or moved already, from Outlook, a rule, another device.
        // Where it was asked to leave, it has left: counted as moved, so
        // its number is spent and its row goes. A Delete from the shade
        // otherwise failed five times over and then said the message was
        // where it was. Unless the message is still there, in which case
        // what was not found is the destination, and so it is for the rest.
        try {
          if (await api.message(remoteIds[uid]!) == null) {
            moved.add(uid);
            continue;
          }
        } catch (e) {
          failure = e;
          continue;
        }
      }
      failure ??= refused;
    }

    if (failure != null) {
      // Some may have gone and others not. Their old numbers point at
      // nothing now, and saying which went is what lets them stay gone from
      // the list and be put back.
      if (moved.isEmpty) throw failure;
      await idMap.forgetMoved(accountId, fromPath, moved);
      throw MovedInPart(
        moved: moved,
        landed: await _numbered(toPath, movedIds),
        cause: failure,
      );
    }

    await idMap.forgetMoved(accountId, fromPath, uids);
    return _numbered(toPath, movedIds);
  }

  /// The numbers of messages the server has just said are in [path]: where
  /// a move landed, or a message was filed. On its word, so one that had
  /// left the folder a moment before is numbered all the same.
  Future<List<int>?> _numbered(String path, List<String> remoteIds) async {
    if (remoteIds.isEmpty) return null;
    final assigned =
        await idMap.uidsFor(accountId, path, remoteIds, here: true);
    return [
      for (final id in remoteIds)
        if (assigned.containsKey(id)) assigned[id]!,
    ];
  }

  @override
  Future<void> appendMessage(
    String path,
    String mimeText, {
    bool seen = true,
    bool draft = false,
  }) async {
    final folderId = await _folderId(path);
    final id = takesWhole(mimeText)
        ? await api.createMessage(folderId, mimeText)
        : await _createInPieces(folderId, mimeText);
    // A message created from MIME arrives unread. Everything the app appends
    // is something the person wrote, so leaving it bold in Drafts would be
    // wrong. But it exists by now: failing to mark it must not read as not
    // saved, or the caller saves another copy.
    if (seen) {
      try {
        await api.setRead(id, true);
      } catch (e) {
        debugPrint('[myemail] appended, but not marked read: $e');
      }
    }
  }

  /// Whether [mimeText] is posted whole by [appendMessage]. Past
  /// [maxMimeBytes] its files go up one by one after the rest of it, and
  /// the rest must be under that on its own: see [_createInPieces].
  bool takesWhole(String mimeText) =>
      utf8.encode(mimeText).length <= maxMimeBytes;

  /// A message too large to post whole, made the way GraphSender sends
  /// one: the message without its files first, then each file put on it,
  /// through an upload session where the file is itself too large. Posted
  /// whole, a draft with a 4 MB file on it was refused every time.
  ///
  /// If a file will not go, the message is taken back out and the failure
  /// thrown: a draft without its files is not the draft, and the copy it
  /// was to replace is still there.
  Future<String> _createInPieces(String folderId, String mimeText) async {
    final words = mimeWithoutFiles(mimeText);
    final size = utf8.encode(words).length;
    if (size > maxMimeBytes) {
      // The message itself, not its files: a picture pasted into the text
      // is the usual cause, and it cannot be split off the way a file can.
      throw SendFailed(
        'The message itself is ${(size / (1024 * 1024)).toStringAsFixed(1)} '
        'MB before any attachments, which is more than Microsoft accepts in '
        'one piece, so it was not saved. Pictures pasted into the message '
        'are the usual cause; attaching them instead works.',
      );
    }
    final id = await api.createMessage(folderId, words);
    try {
      for (final a in attachmentsInMime(mimeText)) {
        await api.attach(
          id,
          name: a.fileName,
          contentType: a.mimeType,
          bytes: a.bytes,
          contentId: a.contentId,
        );
      }
    } catch (_) {
      try {
        await api.delete(id);
      } catch (e) {
        debugPrint('[myemail] a half-saved draft was left: $e');
      }
      rethrow;
    }
    return id;
  }

  /// As received mail, in Graph's JSON: see [filedMessageFromMime].
  ///
  /// The files go up one by one after the message. If one will not, the
  /// message is taken back out and the failure thrown, so the move fails
  /// whole and the original stays where it was: a copy without its files
  /// is not the message.
  @override
  Future<int?> fileMessage(
    String path,
    String mimeText, {
    required bool seen,
    bool flagged = false,
    DateTime? arrived,
  }) async {
    final filed =
        filedMessageFromMime(mimeText, flagged: flagged, arrived: arrived);
    final id = await api.fileMessage(await _folderId(path), filed.message);
    try {
      for (final a in filed.attachments) {
        await api.attach(
          id,
          name: a.fileName,
          contentType: a.mimeType,
          bytes: a.bytes,
          contentId: a.contentId,
        );
      }
    } catch (_) {
      try {
        await api.delete(id);
      } catch (e) {
        debugPrint('[myemail] a half-filed message was left: $e');
      }
      rethrow;
    }
    if (!seen) {
      // Filed read, as it has to be to be filed at all. Unread is a mark,
      // and failing to set it must not undo a move that has happened.
      try {
        await api.setRead(id, false);
      } catch (e) {
        debugPrint('[myemail] filed, but not marked unread: $e');
      }
    }
    return (await _numbered(path, [id]))?.firstOrNull;
  }

  @override
  Future<void> expunge(String path) async {
    // Nothing to do. Graph deletes when asked; there is no two-step mark and
    // sweep to finish.
  }

  @override
  Future<bool> awaitChanges(
    String path, {
    required Duration timeout,
    Future<void>? cancel,
  }) async {
    // Graph's push is a webhook to a public HTTPS endpoint, which an app on a
    // tablet has no way to receive. Waiting out the timeout and reporting
    // nothing is what the interface documents for a server without IDLE, and
    // it degrades the caller to a poll rather than an error.
    await Future.any([
      Future<void>.delayed(timeout),
      ?cancel,
    ]);
    return false;
  }

  @override
  Future<void> close() async {
    _closed = true;
    // One connection to Graph, kept open between requests and let go here.
    api.close();
  }

  /// The Graph id of the folder at [path], for a rule that moves mail
  /// there. Throws for a folder the server does not have.
  Future<String> folderIdOf(String path) => _folderId(path);

  /// Every folder's path by its Graph id, for reading a rule's folder.
  Future<Map<String, String>> folderPathsById() async {
    if (_folderIds.isEmpty) await _listing('folder ids');
    return {
      for (final MapEntry(:key, :value) in _folderIds.entries) value: key,
    };
  }

  // --- plumbing --------------------------------------------------------------

  Future<String> _folderId(String path) async {
    final known = _folderIds[path];
    if (known != null) return known;
    // First call of a session, or a folder made on another device. Not
    // where a listing ended moments ago with nothing changed here since it
    // began: it said the folder is not there. A folder gone from the server
    // and still asked for, by a list on screen or a widget, otherwise cost
    // a walk of the whole mailbox at every ask, beside the tree's own.
    final listed = _listed;
    final age = listed == null ? null : _clock().difference(listed.at);
    if (listed != null &&
        listed.from == api.changeMark &&
        !age!.isNegative &&
        age < notThereFor) {
      debugPrint('[myemail] folder not in the listing of '
          '${age.inSeconds}s ago; not listed again');
    } else {
      await _listing('a folder not known');
    }
    final found = _folderIds[path];
    if (found == null) {
      throw StateError('No such folder on the server: $path');
    }
    return found;
  }

  Future<String> _remoteId(String path, int uid) async {
    final ids = await idMap.remoteIdsFor(accountId, path, [uid]);
    final id = ids[uid];
    if (id == null) {
      throw const ConnectionFailed(
        'That message is not on this device any more. Sync the folder and try '
        'again.',
      );
    }
    return id;
  }

  /// Page back through a folder, newest first, until the cached window has
  /// been covered.
  ///
  /// Numbering happens here, oldest of each page first, so the numbers keep
  /// rising with arrival order for mail arriving in the ordinary way.
  ///
  /// Where it stops. With [downToDate] — the oldest date the sync is asking
  /// about — once a page reaches back past it: every message since then has
  /// been seen, whatever its number. Without it, at the first page holding
  /// a number at or below [downToUid]. That was the only rule once, and it
  /// assumed numbers follow dates, which they do not for mail moved in (a
  /// new number, an old date) or older mail paged in (numbered when first
  /// seen, after the newer mail). A moved-in message below the first page
  /// was never found, and paged-in mail was taken for deleted on the next
  /// sync.
  ///
  /// A sync asks three things of it, new mail, flags and deletions, each a
  /// page of a hundred messages per request to Microsoft. Holding one answer
  /// and sharing it between them was tried and taken out again: a held scan
  /// cannot see mail that arrived since, and a transport that reports a
  /// folder as it was a moment ago is a bug waiting for the moment it
  /// matters. Sharing comes from asking once and passing the answer down,
  /// not from a cache with a timer on it: [lookOnce] answers all three from
  /// one scan, when they reach back to the same date.
  ///
  /// Pages overlap by [_overlap], and each has to hold one of the last
  /// messages of the page before. Pages are asked for by offset, one request
  /// each, so a message leaving the folder between two of them moved every
  /// later one up a place, and the first of the next page was never seen:
  /// the sync then took it for deleted and dropped it from the cache, where
  /// nothing brought it back. When the folder moves by more than the
  /// overlap between two pages, the scan starts again.
  Future<_Scan> _scanBack(
    String path, {
    required int downToUid,
    DateTime? downToDate,
  }) async {
    final folderId = await _folderId(path);
    for (var attempt = 0;; attempt++) {
      final scan = await _scanOnce(
        folderId,
        path,
        downToUid: downToUid,
        downToDate: downToDate,
      );
      if (scan != null) return scan;
      if (attempt >= 2) {
        throw const ConnectionFailed(
          'The folder kept changing while it was being read. Try again in a '
          'moment.',
        );
      }
    }
  }

  /// How many messages each page shares with the one before it.
  static const _overlap = 10;

  /// One pass of [_scanBack], or null if the folder moved under it.
  Future<_Scan?> _scanOnce(
    String folderId,
    String path, {
    required int downToUid,
    DateTime? downToDate,
  }) async {
    // By id, so a message seen on two pages is one message.
    final messages = <String, GraphMessage>{};
    final uids = <String, int>{};
    List<GraphMessage>? previous;

    for (var page = 0;; page++) {
      if (page == _maxPages) {
        return _Scan(
          messages: messages.values.toList(),
          uids: uids,
          complete: false,
        );
      }
      final batch = await api.messages(
        folderId,
        skip: page * (_pageSize - _overlap),
        top: _pageSize,
      );
      if (previous != null) {
        final tail = {
          for (final m in previous.skip(_pageSize - _overlap)) m.id,
        };
        if (!batch.any((m) => tail.contains(m.id))) return null;
      }
      if (batch.isEmpty) break;

      // Oldest first within the page, so the numbers handed out ascend.
      final assigned = await idMap.uidsFor(
        accountId,
        path,
        [for (final m in batch.reversed) m.id],
      );
      for (final m in batch) {
        messages[m.id] = m;
      }
      uids.addAll(assigned);
      previous = batch;

      if (batch.length < _pageSize) break;
      if (downToDate != null) {
        // Newest first, so the last in the page is the oldest seen so far.
        if (batch.last.received.isBefore(downToDate)) break;
        continue;
      }
      // Past the bottom of what was asked for, and no earlier page can hold
      // anything newer, as long as numbers follow dates. One with no number
      // has just left the folder (see GraphIdMap.uidsFor) and says nothing
      // about how far down the page reaches.
      final lowest = batch
          .map((m) => assigned[m.id])
          .nonNulls
          .fold<int>(1 << 62, (a, b) => a < b ? a : b);
      if (lowest <= downToUid) break;
    }

    return _Scan(
      messages: messages.values.toList(),
      uids: uids,
      complete: true,
    );
  }

  Future<List<RemoteHeader>> _headers(
    String path,
    List<GraphMessage> messages,
  ) async {
    if (messages.isEmpty) return const [];
    final uids = await idMap.uidsFor(
      accountId,
      path,
      [for (final m in messages) m.id],
    );
    return [
      for (final m in messages)
        if (uids.containsKey(m.id))
          RemoteHeader(
            uid: uids[m.id]!,
            subject: m.subject,
            from: MailAddress(email: m.fromEmail, name: m.fromName),
            to: [
              for (final t in m.to) MailAddress(email: t.email, name: t.name),
            ],
            cc: [
              for (final t in m.cc) MailAddress(email: t.email, name: t.name),
            ],
            replyTo: replyToBesidesSender(
              [
                for (final t in m.replyTo)
                  MailAddress(email: t.email, name: t.name),
              ],
              MailAddress(email: m.fromEmail, name: m.fromName),
            ),
            isMeeting: m.isMeeting,
            date: m.received,
            isRead: m.isRead,
            isFlagged: m.isFlagged,
            isAnswered: _answered(m),
            isForwarded: _forwarded(m),
            hasAttachments: m.hasAttachments,
            // Graph says only that there are files, not what they are
            // called: asked for after, for the rows that need them.
            attachmentNames: m.hasAttachments ? null : const [],
            sizeBytes: m.sizeBytes ?? 0,
            preview: m.preview,
            messageId: m.internetMessageId,
            // Graph does not return In-Reply-To with a list row, and asking
            // for it costs a second request per message. Threading falls back
            // to the normalised subject for these accounts, which is what it
            // already does for any mail without the header.
            inReplyTo: null,
            // What Exchange groups by, and Outlook shows: the one thing that
            // tells two unrelated messages with one subject apart.
            conversationId: m.conversationId,
            importance: m.importance,
          ),
    ];
  }
}

class _Scan {
  const _Scan({
    required this.messages,
    required this.uids,
    required this.complete,
  });

  /// Newest first, as Graph returns them.
  final List<GraphMessage> messages;
  final Map<String, int> uids;

  /// Whether the scan got as far back as it was asked to, or to the end of
  /// the folder. False when it ran out of pages first.
  final bool complete;

  Iterable<GraphMessage> get reversed => messages.reversed;
}

/// An Outlook item attached to a message, as the file it downloads as.
///
/// Graph names it after the item's subject and gives it no media type, and
/// what it downloads as is the item in MIME. Almost always it is an email
/// dragged into the message, so it is called one (`.eml`): it shows as one,
/// opens in the app as one, and goes to other apps as one. Offered as an
/// unnamed file, Android's choices for it were Google Pay and the launcher.
/// A calendar item or a contact is called that where Graph says so.
MailAttachment attachedItem(GraphAttachment a) {
  final type = a.mimeType.toLowerCase();
  final (mime, extension) = type.startsWith('text/calendar')
      ? ('text/calendar', 'ics')
      : type.contains('vcard')
          ? ('text/vcard', 'vcf')
          : ('message/rfc822', 'eml');
  final name = a.name.trim().isEmpty ? 'Attached item' : a.name.trim();
  return MailAttachment(
    id: a.id,
    name: safeFileName(
      name.toLowerCase().endsWith('.$extension') ? name : '$name.$extension',
    ),
    mimeType: mime,
    sizeBytes: a.sizeBytes,
  );
}

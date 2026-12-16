import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Which folder is the Inbox, the Sent folder and the rest on a Microsoft
/// account, as Microsoft last said, and when it said it.
///
/// Kept because the answer almost never changes and asking cost more than
/// it looked: the question went with every folder listing — each five-minute
/// check, each send, in the app and in the background worker — and it was
/// the request Microsoft turned away most often (19 times in 45 minutes on a
/// work mailbox), which slowed everything else on that mailbox while it
/// was waited out. See GraphTransport.listFolders for when it is asked again.
class WellKnownFolders {
  const WellKnownFolders(this.ids, this.askedAt);

  /// Graph's well-known name (`inbox`, `sentitems`, ...) to the folder's id.
  /// A name the mailbox has no folder for is not here.
  final Map<String, String> ids;

  /// When Microsoft was asked.
  final DateTime askedAt;
}

/// Where [WellKnownFolders] are kept, per account.
abstract class WellKnownFolderStore {
  WellKnownFolders? read(String accountId);
  Future<void> write(String accountId, WellKnownFolders known);
  Future<void> delete(String accountId);
}

/// In preferences, beside the folder list, so the answer outlives a restart
/// and is shared with the background worker, which builds its engine afresh
/// on every run and would otherwise ask every time.
class PrefsWellKnownFolderStore implements WellKnownFolderStore {
  PrefsWellKnownFolderStore(this._prefs);

  final SharedPreferencesWithCache _prefs;

  static String _key(String accountId) => 'graph.wellKnown.v1.$accountId';

  @override
  WellKnownFolders? read(String accountId) {
    final raw = _prefs.getString(_key(accountId));
    if (raw == null || raw.isEmpty) return null;
    // Anything wrong with what is stored reads as nothing stored, and
    // Microsoft is simply asked again.
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      // A copy, not a cast: a cast is checked only as each value is read,
      // which would be later, outside this try.
      return WellKnownFolders(
        Map<String, String>.from(json['ids'] as Map),
        DateTime.parse(json['at'] as String),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(String accountId, WellKnownFolders known) =>
      _prefs.setString(
        _key(accountId),
        jsonEncode({
          'at': known.askedAt.toUtc().toIso8601String(),
          'ids': known.ids,
        }),
      );

  @override
  Future<void> delete(String accountId) => _prefs.remove(_key(accountId));
}

class MemoryWellKnownFolderStore implements WellKnownFolderStore {
  final Map<String, WellKnownFolders> _kept = {};

  @override
  WellKnownFolders? read(String accountId) => _kept[accountId];

  @override
  Future<void> write(String accountId, WellKnownFolders known) async =>
      _kept[accountId] = WellKnownFolders(Map.of(known.ids), known.askedAt);

  @override
  Future<void> delete(String accountId) async => _kept.remove(accountId);
}

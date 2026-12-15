import 'dart:convert';

import 'package:flutter/foundation.dart';

/// Settings, Claude (Duet): which accounts' Inboxes go to Ron's connector for
/// Claude (C:/dev/myemail-duet, on Vercel), where Duet reads them. The upload
/// key is not here: it is kept with the account secrets.
@immutable
class DuetSettings {
  const DuetSettings({
    this.enabled = false,
    this.server = defaultServer,
    this.accounts = const {},
    this.readOnce = const {},
    this.meetingsAccountId,
  });

  static const defaultServer = 'https://myemail-duet.vercel.app';

  final bool enabled;

  /// The connector's address, without a path.
  final String server;

  /// The accounts whose Inboxes are sent, by id.
  final Set<String> accounts;

  /// Of those, the ones whose messages the connector deletes once Duet has
  /// read them, or after a day: Hadco's. Only the last day's mail is sent.
  final Set<String> readOnce;

  /// The account whose calendar Duet may add meetings to, by id: its main
  /// calendar, with nobody invited (see `takeDuetMeetingsIfDue`). Null, the
  /// default, for none: what Duet asks for then waits on the connector
  /// until it expires.
  final String? meetingsAccountId;

  /// [typed] as a connector's address to keep: https, with a host, no
  /// more than a path after it and no slash at its end; null where it is
  /// not one. The upload key goes to it with the mail.
  static String? addressOf(String typed) {
    final text = typed.trim();
    if (text.contains(RegExp(r'\s'))) return null;
    final uri = Uri.tryParse(text);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    return text.replaceAll(RegExp(r'/+$'), '');
  }

  /// Whether [address] is one whose mail is sent read-once at first: Hadco's.
  static bool readOnceByDefault(String address) =>
      address.toLowerCase().trim().endsWith('@hadco-metal.com');

  DuetSettings copyWith({
    bool? enabled,
    String? server,
    Set<String>? accounts,
    Set<String>? readOnce,
    Object? meetingsAccountId = _keep,
  }) =>
      DuetSettings(
        enabled: enabled ?? this.enabled,
        server: server ?? this.server,
        accounts: accounts ?? this.accounts,
        readOnce: readOnce ?? this.readOnce,
        meetingsAccountId: identical(meetingsAccountId, _keep)
            ? this.meetingsAccountId
            : meetingsAccountId as String?,
      );

  String toJson() => jsonEncode({
        'enabled': enabled,
        'server': server,
        'accounts': accounts.toList()..sort(),
        'readOnce': readOnce.toList()..sort(),
        'meetingsAccountId': ?meetingsAccountId,
      });

  /// Read back, or the defaults for nothing kept or something unreadable.
  /// A record from before Duet could add meetings has no account for them:
  /// off.
  static DuetSettings fromJson(String? text) {
    if (text == null || text.isEmpty) return const DuetSettings();
    try {
      final j = jsonDecode(text);
      if (j is! Map) return const DuetSettings();
      Set<String> ids(Object? v) => {
            for (final s in v is List ? v : const [])
              if (s is String && s.isNotEmpty) s,
          };
      final server = j['server'];
      final meetings = j['meetingsAccountId'];
      return DuetSettings(
        enabled: j['enabled'] == true,
        server: server is String && server.trim().isNotEmpty
            ? server.trim()
            : defaultServer,
        accounts: ids(j['accounts']),
        readOnce: ids(j['readOnce']),
        meetingsAccountId:
            meetings is String && meetings.isNotEmpty ? meetings : null,
      );
    } on FormatException {
      return const DuetSettings();
    }
  }

  @override
  bool operator ==(Object other) =>
      other is DuetSettings &&
      other.enabled == enabled &&
      other.server == server &&
      setEquals(other.accounts, accounts) &&
      setEquals(other.readOnce, readOnce) &&
      other.meetingsAccountId == meetingsAccountId;

  @override
  int get hashCode => Object.hash(
        enabled,
        server,
        Object.hashAllUnordered(accounts),
        Object.hashAllUnordered(readOnce),
        meetingsAccountId,
      );
}

const _keep = Object();

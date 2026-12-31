import 'dart:convert';

import 'package:cryptography/dart.dart' show DartSha256;
import 'package:flutter/foundation.dart';

import 'synced_contact.dart';

/// Whether two contacts, one the sync could not place ([subject]) and one
/// it may be ([candidate]), look like one person: what they have in common,
/// what the first would add to the other, and what they hold differently.
/// Only for Ron to judge by, and for which matches start ticked on the list
/// of likely matches: nothing is written from it.
@immutable
class ContactMatch {
  const ContactMatch._({
    required this.likely,
    required this.sameName,
    required this.common,
    required this.adds,
    required this.differs,
    required this.version,
  });

  factory ContactMatch.of(
    SyncedContact subject,
    SyncedContact candidate,
    ContactNormaliser norm,
  ) {
    final common = <String>[];
    final adds = <(ContactField, String)>[];
    final differs = <(ContactField, String, String)>[];

    // An email or a number they share, wherever each keeps it.
    final emails = _emails(candidate, norm);
    final phones = _phones(candidate, norm);
    final mineE = _emails(subject, norm);
    final mineP = _phones(subject, norm);
    for (final MapEntry(:key, :value) in {...mineE, ...mineP}.entries) {
      if (emails.containsKey(key) || phones.containsKey(key)) common.add(value);
    }

    for (final f in ContactField.values) {
      final a = subject[f];
      final b = candidate[f];
      if (a == null) continue;
      if (f.isList) {
        final there = {
          for (final v in candidate.list(f)) ?norm.itemKey(f, v),
        };
        final more = [
          for (final v in subject.list(f))
            if (!there.contains(norm.itemKey(f, v)) &&
                !phones.containsKey(norm.phoneKey(v)))
              v,
        ];
        if (more.isNotEmpty) adds.add((f, more.join(', ')));
      } else if (f == ContactField.mobile &&
          phones.containsKey(norm.phoneKey(a as String))) {
        continue;
      } else if (b == null) {
        adds.add((f, _said(f, a)));
      } else if (f.kind == ContactValueKind.address
          ? !norm.same(f, a, b) &&
                !ContactNormaliser.sameAddressWords(
                  b as ContactAddress,
                  a as ContactAddress,
                )
          : !norm.same(f, a, b) && _words(f, a) != _words(f, b)) {
        differs.add((f, _said(f, a), _said(f, b)));
      }
    }

    final sameName = _name(subject) != null && _name(subject) == _name(candidate);
    final words = _name(subject)?.split(' ').length ?? 0;
    bool apart(Map<String, String> x, Map<String, String> y) =>
        x.isNotEmpty && y.isNotEmpty && !x.keys.any(y.containsKey);
    final born = differs.any((d) => d.$1 == ContactField.birthday);
    return ContactMatch._(
      // The very same name, and either an email or a number in common, or
      // a name of two words or more with nothing that speaks against it:
      // Pat is many people, and two Ann Coles on two numbers may be two.
      likely:
          sameName &&
          !born &&
          (common.isNotEmpty ||
              (words > 1 && !apart(mineE, emails) && !apart(mineP, phones))),
      sameName: sameName,
      common: List.unmodifiable(common),
      adds: List.unmodifiable(adds),
      differs: List.unmodifiable(differs),
      version: _hash([_sorted(subject), _sorted(candidate)]),
    );
  }

  /// Plainly one person: ticked to begin with.
  final bool likely;

  /// The same full name, its suffix included, signs and capitals aside.
  final bool sameName;

  /// The emails and numbers both hold.
  final List<String> common;

  /// What only the first holds, by detail.
  final List<(ContactField, String)> adds;

  /// What they hold differently: the first's value, then the other's.
  final List<(ContactField, String, String)> differs;

  /// The two contacts as compared, in a short stable form (the first 16 hex
  /// of a SHA-256, so no contact's values are in it).
  final String version;

  static Map<String, String> _emails(SyncedContact c, ContactNormaliser n) => {
    for (final e in c.list(ContactField.emails))
      ?n.itemKey(ContactField.emails, e): e,
  };

  static Map<String, String> _phones(SyncedContact c, ContactNormaliser n) => {
    for (final p in [
      ?c.text(ContactField.mobile),
      ...c.list(ContactField.homePhones),
      ...c.list(ContactField.workPhones),
    ])
      ?n.phoneKey(p): p,
  };

  /// The full name with its suffix, by its words.
  static String? _name(SyncedContact c) {
    final name = c.copyableName;
    if (name == null) return null;
    final words = _split(
      [ContactNormaliser.fullNameKey(name), name.suffix].nonNulls.join(' '),
    );
    return words.isEmpty ? null : words.join(' ');
  }

  /// [v] by its words alone.
  static String _words(ContactField f, Object v) =>
      _split(SyncedContact.describe(f, v)).join(' ');

  static List<String> _split(String s) => [
    for (final w in s.toLowerCase().split(
      RegExp(r'[^\p{L}\p{N}\p{M}]+', unicode: true),
    ))
      if (w.isNotEmpty) w,
  ];

  static String _said(ContactField f, Object v) => SyncedContact.describe(
    f,
    v,
  ).trim().replaceAll(RegExp(r'\s*[\r\n]+\s*'), ', ');

  static List<Object?> _sorted(SyncedContact c) => [
    for (final f in ContactField.values)
      if (c[f] case final value?) [f.name, SyncedContact.valueToJson(value)],
  ];

  static String _hash(Object? of) => [
    for (final b
        in const DartSha256().hashSync(utf8.encode(jsonEncode(of))).bytes.take(
          8,
        ))
      b.toRadixString(16).padLeft(2, '0'),
  ].join();
}

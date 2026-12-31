import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:cryptography/dart.dart' show DartSha256;
import 'package:flutter/foundation.dart' show immutable;

import 'synced_contact.dart';

// Merge, under Needs a look: one contact made of both sides' of a pair
// whose details differ, so that nothing either side holds is lost (Ron,
// 2026-12-31). Pure rules: the screen shows what they give, the runner
// writes it, and both work it out here from the same two contacts.
//
// Contact data all through: never logged ([toString] names no value).

/// Whose value of a detail the merged contact takes.
enum ContactPick {
  google,
  graph,

  /// Both, joined: notes alone, which have room for both.
  both;

  static ContactPick of(ContactSide side) =>
      side == ContactSide.google ? google : graph;
}

/// A value that was not picked, and where the merge keeps it.
@immutable
class ContactKept {
  const ContactKept(this.field, this.value, this.place);

  /// The detail it is a value of, and the value as one line.
  final ContactField field;
  final String value;

  /// The free place it goes to; [ContactField.notes] for a line there.
  final ContactField place;

  @override
  String toString() => 'ContactKept(${field.name} in ${place.name})';
}

/// Two contacts of one pair whose details differ, as they were last
/// synced, to be made one.
///
/// Each of [fields] has room for one value. [suggested] is the fuller one:
/// the one that holds all of the other and more. Where neither does, it is
/// that of the contact edited last, when both edits are known to be a
/// person's own; else nothing, and Ron chooses.
@immutable
class ContactMergeDraft {
  const ContactMergeDraft._({
    required this.google,
    required this.graph,
    required this.fields,
    required this.left,
    required this.normaliser,
    this.googleEditedAt,
    this.graphEditedAt,
  });

  /// The draft for [differing], the details an item lists, of [google] and
  /// [graph]. Null when none of them differs any more, or can be merged: a
  /// birthday without a year never travels, so two of those stay as they
  /// are.
  static ContactMergeDraft? of({
    required SyncedContact google,
    required SyncedContact graph,
    required Iterable<ContactField> differing,
    required ContactNormaliser normaliser,
    DateTime? googleEditedAt,
    DateTime? graphEditedAt,
  }) {
    final asked = differing.toSet();
    final fields = <ContactField>[];
    final left = <ContactField>[];
    for (final f in ContactField.values) {
      if (!asked.contains(f) || f.isList) continue;
      final g = _value(google, f);
      final h = _value(graph, f);
      if (normaliser.same(f, g, h)) continue;
      final can = g != null && h != null && (_travels(g) || _travels(h));
      (can ? fields : left).add(f);
    }
    final draft = ContactMergeDraft._(
      google: google,
      graph: graph,
      fields: fields,
      left: left,
      normaliser: normaliser,
      googleEditedAt: googleEditedAt,
      graphEditedAt: graphEditedAt,
    );
    return draft.fields.isEmpty ? null : draft;
  }

  final SyncedContact google;
  final SyncedContact graph;

  /// The details to choose, in the order the sync keeps them.
  final List<ContactField> fields;

  /// Those that differ and cannot be merged: listed again on their own
  /// once the rest is.
  final List<ContactField> left;
  final ContactNormaliser normaliser;

  /// When each contact was last edited, where that is known to have been
  /// a person's edit and not the sync's own write; null where it is not.
  final DateTime? googleEditedAt;
  final DateTime? graphEditedAt;

  /// [f]'s value on [pick]'s side, as the screen shows it; empty for
  /// [ContactPick.both].
  String shown(ContactField f, ContactPick pick) => switch (pick) {
    ContactPick.google => SyncedContact.describe(f, _value(google, f)),
    ContactPick.graph => SyncedContact.describe(f, _value(graph, f)),
    ContactPick.both => '',
  };

  /// What may be picked for [f]: a birthday without a year may not.
  List<ContactPick> options(ContactField f) => [
    if (f == ContactField.notes) ContactPick.both,
    if (_travels(_value(google, f))) ContactPick.google,
    if (_travels(_value(graph, f))) ContactPick.graph,
  ];

  /// The pick suggested for [f], or null where Ron has to choose.
  ContactPick? suggested(ContactField f) {
    final offered = options(f);
    if (offered.length == 1 || f == ContactField.notes) return offered.first;
    final g = _value(google, f);
    final h = _value(graph, f);
    // The same words: the one better split into its parts, and with
    // nothing between them Gmail's, since neither loses anything.
    final gSays = _says(f, g, h);
    final hSays = _says(f, h, g);
    if (gSays && hSays) {
      final more = _parts(h).compareTo(_parts(g));
      if (more != 0) return more > 0 ? ContactPick.graph : ContactPick.google;
      return _later ?? ContactPick.google;
    }
    if (gSays || _holds(f, g, h)) return ContactPick.google;
    if (hSays || _holds(f, h, g)) return ContactPick.graph;
    return _later;
  }

  /// The side edited last, where both times are known.
  ContactPick? get _later {
    final gAt = googleEditedAt;
    final hAt = graphEditedAt;
    if (gAt == null || hAt == null || gAt.isAtSameMomentAs(hAt)) return null;
    return gAt.isAfter(hAt) ? ContactPick.google : ContactPick.graph;
  }

  /// [picks] with the suggestion for every detail not among them; a detail
  /// with neither is left out, and so is a pick not offered.
  Map<ContactField, ContactPick> filled(Map<ContactField, ContactPick> picks) =>
      {
        for (final f in fields)
          f: ?(options(f).contains(picks[f]) ? picks[f] : suggested(f)),
      };

  /// What the draft was made from, in a short stable form (the first 16
  /// hex of a SHA-256, so no contact's values are in it): an answer counts
  /// only while the pair is as it was shown.
  String get version {
    final hash = const DartSha256().hashSync(
      utf8.encode(
        jsonEncode([
          _sorted(google),
          _sorted(graph),
          for (final f in fields) f.name,
        ]),
      ),
    );
    return [
      for (final b in hash.bytes.take(8)) b.toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  static List<Object?> _sorted(SyncedContact c) => [
    for (final f in ContactField.values)
      if (c[f] case final value?) [f.name, SyncedContact.valueToJson(value)],
  ];

  /// The merged contact with [picks], or null while a detail has none.
  ///
  /// Every value not picked is kept, unless the one picked holds all of
  /// it: a mobile number in a free home, else work phone; a home or work
  /// address in Other address; a name in the nickname; where that is taken,
  /// and for every other detail, as a line in the notes. Notes joined are
  /// Gmail's, then what Hadco's say that Gmail's do not, line by line.
  /// One side's notes picked replace the other's: Ron's own choice.
  ContactMerge? merge(Map<ContactField, ContactPick> picks) {
    for (final f in fields) {
      if (!options(f).contains(picks[f])) return null;
    }
    var g = google;
    var h = graph;
    final touched = <ContactField>{...fields};
    final kept = <ContactKept>[];
    final lines = <String>[];
    // A job title, department and company that go together, on one line.
    final post = <String>[];

    void both(ContactField f, Object? value) {
      g = g.withValue(f, value);
      h = h.withValue(f, value);
      touched.add(f);
    }

    void note(ContactField f, String value) =>
        kept.add(ContactKept(f, value, ContactField.notes));

    // Free on both sides, and not itself a detail being chosen.
    bool free(ContactField f) =>
        !fields.contains(f) && g[f] == null && h[f] == null;

    for (final f in fields) {
      if (f == ContactField.notes) continue;
      final picked = picks[f] == ContactPick.google
          ? _value(google, f)
          : _value(graph, f);
      final other = picks[f] == ContactPick.google
          ? _value(graph, f)
          : _value(google, f);
      both(f, picked);
      if (_holds(f, picked, other) || _says(f, picked, other)) continue;
      final value = _oneLine(SyncedContact.describe(f, other));
      // How a name is said is no part of it as shown: a line of its own.
      if (other is ContactName) {
        final said = [other.phoneticGiven, other.phoneticFamily].nonNulls;
        final now = picked! as ContactName;
        if (said.isNotEmpty &&
            !_partsIn([
              (other.phoneticGiven, now.phoneticGiven),
              (other.phoneticFamily, now.phoneticFamily),
            ])) {
          lines.add('Other name, as said: ${said.join(' ')}');
          note(f, said.join(' '));
        }
        if (_wordsIn(other.shown, now.shown)) continue;
      }
      if (value.isEmpty) continue;
      switch (f) {
        case ContactField.mobile:
          const lists = [ContactField.homePhones, ContactField.workPhones];
          touched.addAll(lists);
          final number = other! as String;
          final key = normaliser.phoneKey(number);
          bool has(SyncedContact c, ContactField f) =>
              c.list(f).any((n) => normaliser.itemKey(f, n) == key);
          // Room by what either side holds, a number held twice counted
          // twice: Outlook takes so many entries, not so many numbers.
          bool room(ContactField f) =>
              g.list(f).length < f.slots! &&
              h.list(f).length < f.slots! &&
              {
                    for (final n in [...g.list(f), ...h.list(f)])
                      ?normaliser.itemKey(f, n),
                  }.length <
                  f.slots!;
          // Where either side has it already, else the first with room.
          final to =
              lists.firstWhereOrNull(
                (f) =>
                    has(h, f) ||
                    (has(g, f) && h.list(f).length < f.slots!),
              ) ??
              lists.firstWhereOrNull(room);
          if (to == null) {
            lines.add('Other mobile: $value');
            note(f, value);
            continue;
          }
          final there = has(g, to) && has(h, to);
          if (!has(g, to)) g = g.withValue(to, [...g.list(to), number]);
          if (!has(h, to)) h = h.withValue(to, [...h.list(to), number]);
          if (!there) kept.add(ContactKept(f, value, to));
        case ContactField.homeAddress || ContactField.workAddress
            when free(ContactField.otherAddress):
          both(ContactField.otherAddress, other);
          kept.add(ContactKept(f, value, ContactField.otherAddress));
        case ContactField.name when free(ContactField.nickname):
          final nickname = _nickname(
            picked! as ContactName,
            other! as ContactName,
          );
          both(ContactField.nickname, nickname);
          kept.add(ContactKept(f, nickname, ContactField.nickname));
        case ContactField.jobTitle ||
            ContactField.department ||
            ContactField.company:
          post.add(value);
          note(f, value);
        default:
          lines.add('Other ${_words[f]}: $value');
          note(f, value);
      }
    }
    if (post.isNotEmpty) {
      // As it is read: the job title before the company.
      final order = [
        ContactField.jobTitle,
        ContactField.department,
        ContactField.company,
      ];
      final said = [
        for (final f in order)
          for (final k in kept)
            if (k.field == f && k.place == ContactField.notes) k.value,
      ];
      lines.insert(0, 'Also: ${said.join(', ')}');
    }

    ContactNotes? gNotes = google.notes;
    ContactNotes? hNotes = graph.notes;
    if (fields.contains(ContactField.notes)) {
      final chosen = switch (picks[ContactField.notes]!) {
        ContactPick.google => gNotes,
        ContactPick.graph => hNotes,
        ContactPick.both => _joined(gNotes!, hNotes!),
      };
      gNotes = chosen;
      hNotes = chosen;
    }
    if (lines.isNotEmpty) {
      gNotes = _withLines(gNotes, lines);
      hNotes = _withLines(hNotes, lines);
      touched.add(ContactField.notes);
    }
    if (touched.contains(ContactField.notes)) {
      g = g.withValue(ContactField.notes, gNotes);
      h = h.withValue(ContactField.notes, hNotes);
    }

    SyncedContact only(SyncedContact c) =>
        SyncedContact({for (final f in touched) f: c[f]});
    return ContactMerge(
      fields: touched,
      differing: fields,
      left: left,
      googleSeen: only(google),
      graphSeen: only(graph),
      google: only(g),
      graph: only(h),
      kept: kept,
    );
  }

  /// A name not picked, as a nickname: the given name alone where that is
  /// all that differs (Bob for Robert Cole), else the whole name, its
  /// title and suffix with it.
  static String _nickname(ContactName picked, ContactName other) {
    String? key(String? s) => ContactNormaliser.textKey(s);
    final given = other.given;
    return given != null &&
            key(given) != key(picked.given) &&
            key(other.family) == key(picked.family) &&
            key(other.middle) == key(picked.middle) &&
            key(other.prefix) == key(picked.prefix) &&
            key(other.suffix) == key(picked.suffix)
        ? given
        : other.shown;
  }

  /// Whether [a] holds all [b] says, and more: [b]'s words are found
  /// together in [a]; for a name or an address, part by part. Never for a
  /// phone, a web page or a birthday, of which one value holds no other.
  static bool _holds(ContactField f, Object? a, Object? b) {
    switch (f.kind) {
      case ContactValueKind.text:
        return _wordsIn(b as String?, a as String?);
      case ContactValueKind.name:
        final x = a! as ContactName;
        final y = b! as ContactName;
        if (!x.hasParts || !y.hasParts) {
          return y.phoneticGiven == null &&
              y.phoneticFamily == null &&
              _wordsIn(y.shown, x.shown);
        }
        return _partsIn([
          (y.given, x.given),
          (y.middle, x.middle),
          (y.family, x.family),
          (y.prefix, x.prefix),
          (y.suffix, x.suffix),
          (y.phoneticGiven, x.phoneticGiven),
          (y.phoneticFamily, x.phoneticFamily),
        ]);
      case ContactValueKind.address:
        final x = a! as ContactAddress;
        final y = b! as ContactAddress;
        final country = ContactNormaliser.countryKey(y.country);
        if (country != null &&
            country != ContactNormaliser.countryKey(x.country)) {
          return false;
        }
        return _partsIn([
          (y.street, x.street),
          (y.city, x.city),
          (y.region, x.region),
          (y.postalCode, x.postalCode),
        ]);
      default:
        return false;
    }
  }

  /// Whether the name or address [a] is made of the very words of [b],
  /// only split into parts otherwise, or an address's in another order: an
  /// address whose city also holds the state and postal code, say. Kept
  /// beside [a], [b] would be the same thing twice. Not where [b] has a
  /// country, or a way of saying the name, that [a] lacks.
  static bool _says(ContactField f, Object? a, Object? b) {
    bool same(List<String> x, List<String> y) =>
        x.isNotEmpty && const ListEquality<String>().equals(x, y);
    switch (f.kind) {
      case ContactValueKind.name:
        final x = a! as ContactName;
        final y = b! as ContactName;
        return _partsIn([
              (y.phoneticGiven, x.phoneticGiven),
              (y.phoneticFamily, x.phoneticFamily),
            ]) &&
            same(_split(x.shown), _split(y.shown));
      case ContactValueKind.address:
        final x = a! as ContactAddress;
        final y = b! as ContactAddress;
        final country = ContactNormaliser.countryKey(y.country);
        List<String> words(ContactAddress c) => _split(
          [c.street, c.city, c.region, c.postalCode].nonNulls.join(' '),
        );
        return (country == null ||
                country == ContactNormaliser.countryKey(x.country)) &&
            same(words(x)..sort(), words(y)..sort());
      default:
        return false;
    }
  }

  /// How many parts a name or an address is split into.
  static int _parts(Object? v) => switch (v) {
    final ContactName n => [
      n.given,
      n.middle,
      n.family,
      n.prefix,
      n.suffix,
      n.phoneticGiven,
      n.phoneticFamily,
    ].nonNulls.length,
    final ContactAddress a => [
      a.street,
      a.city,
      a.region,
      a.postalCode,
      a.country,
    ].nonNulls.length,
    _ => 0,
  };

  /// Every part there is ([$1]) is in the one it is compared with ([$2]).
  static bool _partsIn(List<(String?, String?)> parts) => parts.every(
    (p) => p.$1 == null || (p.$2 != null && _wordsIn(p.$1, p.$2)),
  );

  /// Whether [b]'s words are in [a], together and in order. Without a word
  /// in it (a sign, an emoji), [b] is in [a] only when the two are one.
  static bool _wordsIn(String? b, String? a) {
    final small = _split(b);
    final large = _split(a);
    if (small.isEmpty) {
      return ContactNormaliser.textKey(b) == ContactNormaliser.textKey(a);
    }
    for (var at = 0; at + small.length <= large.length; at++) {
      var all = true;
      for (var i = 0; i < small.length && all; i++) {
        all = large[at + i] == small[i];
      }
      if (all) return true;
    }
    return false;
  }

  static List<String> _split(String? s) => [
    for (final w in (s ?? '').toLowerCase().split(
      RegExp(r'[^\p{L}\p{N}\p{M}]+', unicode: true),
    ))
      if (w.isNotEmpty) w,
  ];

  static String _oneLine(String s) =>
      s.trim().replaceAll(RegExp(r'\s*[\r\n]+\s*'), ', ');

  static List<String> _lines(ContactNotes? notes) =>
      (notes?.text ?? '').replaceAll('\r\n', '\n').replaceAll('\r', '\n').split(
        '\n',
      );

  /// [g], then the lines of [h] that [g] has not. Where one has every line
  /// of the other, it is the joined notes as it stands.
  static ContactNotes _joined(ContactNotes g, ContactNotes h) {
    Set<String> keys(ContactNotes n) => {
      for (final l in _lines(n)) ?ContactNormaliser.textKey(l),
    };
    final inG = keys(g);
    final inH = keys(h);
    if (inG.containsAll(inH)) return g;
    if (inH.containsAll(inG)) return h;
    final rest = [
      for (final l in _lines(h))
        if (ContactNormaliser.textKey(l) == null ||
            !inG.contains(ContactNormaliser.textKey(l)))
          l.trimRight(),
    ].join('\n').replaceAll(RegExp(r'\n{3,}'), '\n\n');
    return ContactNotes(
      '${_lines(g).join('\n').trim()}\n\n${rest.trim()}',
    );
  }

  /// [notes] with each of [lines] it has not got yet under it.
  static ContactNotes? _withLines(ContactNotes? notes, List<String> lines) {
    final have = {
      for (final l in _lines(notes)) ?ContactNormaliser.textKey(l),
    };
    final add = [
      for (final l in lines)
        if (!have.contains(ContactNormaliser.textKey(l))) l,
    ];
    if (add.isEmpty) return notes;
    final text = _lines(notes).join('\n').trim();
    return ContactNotes([if (text.isNotEmpty) text, ...add].join('\n'));
  }

  static bool _travels(Object? value) =>
      value is! ContactBirthday || value.hasYear;

  /// For the name, only one that is a name ([SyncedContact.copyableName]).
  static Object? _value(SyncedContact c, ContactField f) =>
      f == ContactField.name ? c.copyableName : c[f];

  /// The details that get a line of their own in the notes, in words.
  static const _words = {
    ContactField.name: 'name',
    ContactField.nickname: 'nickname',
    ContactField.homeAddress: 'home address',
    ContactField.workAddress: 'work address',
    ContactField.otherAddress: 'address',
    ContactField.office: 'office',
    ContactField.birthday: 'birthday',
    ContactField.spouse: 'spouse',
    ContactField.manager: 'manager',
    ContactField.assistant: 'assistant',
    ContactField.webPage: 'web page',
  };

  @override
  String toString() => 'ContactMergeDraft(${fields.map((f) => f.name)})';
}

/// A merge Ron approved: what each side is to hold of [fields], and what
/// each held when he did. Kept with his answer until it is written.
@immutable
class ContactMerge {
  const ContactMerge({
    required this.fields,
    required this.differing,
    this.left = const [],
    required this.googleSeen,
    required this.graphSeen,
    required this.google,
    required this.graph,
    this.kept = const [],
  });

  /// Every detail the merge writes or looked at for room.
  final Set<ContactField> fields;

  /// Those that differed, which Ron chose.
  final List<ContactField> differing;

  /// Those it could not merge ([ContactMergeDraft.left]).
  final List<ContactField> left;

  final SyncedContact googleSeen;
  final SyncedContact graphSeen;
  final SyncedContact google;
  final SyncedContact graph;

  /// The values not picked, and where each goes: for the screen, and not
  /// kept with the answer.
  final List<ContactKept> kept;

  /// [f] as the merged contact holds it, in words.
  String shown(ContactField f) =>
      SyncedContact.describe(f, google[f] ?? graph[f]);

  /// Whether the two contacts, as they are now, are still those Ron saw:
  /// each detail as it was then, or already as the merge makes it (a run
  /// that stopped between its two writes). Otherwise nothing of it may be
  /// written: it would undo an edit made since.
  bool standsOn(
    SyncedContact googleNow,
    SyncedContact graphNow,
    ContactNormaliser norm,
  ) => fields.every((f) {
    bool as(SyncedContact now, SyncedContact seen, SyncedContact made) =>
        norm.equivalent(f, now[f], seen[f]) ||
        norm.equivalent(f, now[f], made[f]);
    return as(googleNow, googleSeen, google) && as(graphNow, graphSeen, graph);
  });

  Map<String, Object?> toJson() => {
    'fields': [for (final f in fields) f.name],
    'differing': [for (final f in differing) f.name],
    'left': [for (final f in left) f.name],
    'googleSeen': googleSeen.toJson(),
    'graphSeen': graphSeen.toJson(),
    'google': google.toJson(),
    'graph': graph.toJson(),
  };

  /// Null for anything [toJson] did not write whole.
  static ContactMerge? fromJson(Object? json) {
    if (json is! Map) return null;
    List<ContactField>? names(Object? list) {
      if (list is! List) return null;
      final fields = [
        for (final n in list) n is String ? ContactField.byName(n) : null,
      ];
      return fields.contains(null) ? null : fields.nonNulls.toList();
    }

    final fields = names(json['fields']);
    final differing = names(json['differing']);
    final left = names(json['left']);
    if (fields == null || differing == null || left == null) return null;
    if (differing.isEmpty) return null;
    for (final k in const ['googleSeen', 'graphSeen', 'google', 'graph']) {
      if (json[k] is! Map) return null;
    }
    return ContactMerge(
      fields: fields.toSet(),
      differing: differing,
      left: left,
      googleSeen: SyncedContact.fromJson(json['googleSeen']),
      graphSeen: SyncedContact.fromJson(json['graphSeen']),
      google: SyncedContact.fromJson(json['google']),
      graph: SyncedContact.fromJson(json['graph']),
    );
  }

  @override
  String toString() => 'ContactMerge(${fields.map((f) => f.name)})';
}

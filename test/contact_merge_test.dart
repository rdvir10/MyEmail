import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/domain/contact_merge.dart';
import 'package:myemail/domain/synced_contact.dart';

/// The rules of Merge under Needs a look: which value is suggested, where
/// the other one is kept, and when an approved merge may still be written.
void main() {
  final norm = ContactNormaliser(region: 'US');
  const google = ContactPick.google;
  const graph = ContactPick.graph;
  const both = ContactPick.both;

  SyncedContact c(Map<ContactField, Object?> values) => SyncedContact(values);

  /// The draft of two contacts, every single detail asked about.
  ContactMergeDraft? draft(
    SyncedContact g,
    SyncedContact h, {
    DateTime? gAt,
    DateTime? hAt,
  }) => ContactMergeDraft.of(
    google: g,
    graph: h,
    differing: ContactField.values,
    normaliser: norm,
    googleEditedAt: gAt,
    graphEditedAt: hAt,
  );

  /// What is suggested for [f] where Gmail holds [g] and Hadco [h].
  ContactPick? suggested(ContactField f, Object g, Object h) =>
      draft(c({f: g}), c({f: h}))!.suggested(f);

  String? notes(SyncedContact s) => s.notes?.text;

  ContactAddress address(String? street, {String? city, String? zip}) =>
      ContactAddress.of(street: street, city: city, postalCode: zip)!;

  group('the same words split otherwise are one value', () {
    const work = ContactField.workAddress;
    ContactAddress us(
      String street,
      String city, {
      String? region,
      String? zip,
      String? country = 'United States of America',
    }) => ContactAddress.of(
      street: street,
      city: city,
      region: region,
      postalCode: zip,
      country: country,
    )!;
    final split = us('1 Elm St', 'Troy', region: 'NY', zip: '12180');
    final lump = us('1 Elm St', 'Troy, NY 12180');

    /// The merge, by the suggestion alone, which has nothing to keep.
    ContactMerge clean(ContactField f, Object g, Object h) {
      final d = draft(c({f: g}), c({f: h}))!;
      final m = d.merge(d.filled(const {}))!;
      expect(m.kept, isEmpty);
      expect(m.fields, {f});
      return m;
    }

    test('an address: the one better split, and no Other address', () {
      expect(clean(work, split, lump).graph.address(work), split);
      expect(clean(work, lump, split).google.address(work), split);
      // Taken the other way by Ron, it is not kept twice either.
      final d = draft(c({work: split}), c({work: lump}))!;
      expect(d.merge({work: graph})!.kept, isEmpty);
      // The country written otherwise, and the lines in another order.
      clean(work, split, us('1 Elm St', 'Troy, NY 12180', country: 'US'));
      clean(
        work,
        us('Suite 150\n1 Elm St', 'Troy', region: 'NY', zip: '12180'),
        us('1 Elm St\nSuite 150', 'Troy', region: 'NY', zip: '12180'),
      );
    });

    test('an address however it is split, its country in any part too', () {
      // Every way to put the parts, in order, into Outlook's or Gmail's.
      const said = ['1 Elm St', 'Troy', 'NY', '12180'];
      for (final country in ['United States of America', 'USA', 'US']) {
        final whole = us(
          said[0],
          said[1],
          region: said[2],
          zip: said[3],
          country: country,
        );
        final parts = [...said, country];
        var ways = 0;
        for (var bits = 0; bits < 16; bits++) {
          final lumps = <String>[parts.first];
          for (var i = 1; i < 5; i++) {
            (bits >> (i - 1)) & 1 == 1
                ? lumps.add(parts[i])
                : lumps.last = '${lumps.last}, ${parts[i]}';
          }
          String? at(int i) => i < lumps.length ? lumps[i] : null;
          final other = ContactAddress.of(
            street: at(0),
            city: at(1),
            region: at(2),
            postalCode: at(3),
            country: at(4),
          )!;
          if (other == whole) continue;
          ways++;
          // The whole one is marked, on either side, and nothing kept.
          expect(clean(work, whole, other).graph.address(work), whole);
          expect(clean(work, other, whole).google.address(work), whole);
          final d = draft(c({work: whole}), c({work: other}))!;
          expect(d.merge({work: graph})!.kept, isEmpty, reason: '$lumps');
        }
        expect(ways, 15);
      }
    });

    test('a country written otherwise in a lump is the same one, another '
        'is not', () {
      clean(work, split, us('1 Elm St, Troy, NY 12180, U.S.A.', '',
          country: null));
      clean(work, split, us('1 Elm St', 'Troy, NY 12180, United States',
          country: null));
      final canada = us('1 Elm St, Troy, NY 12180, Canada', '', country: null);
      final d = draft(c({work: split}), c({work: canada}))!;
      expect(d.merge({work: google})!.kept, hasLength(1));
      // Its country written twice, in the lump and by itself.
      clean(work, split, us('1 Elm St, Troy, NY 12180, USA', ''));
      // A state is no country.
      final ga = us('1 Elm St', 'Rome', region: 'Georgia', country: null);
      final rome = us('1 Elm St', 'Rome', country: null);
      final e = draft(c({work: rome}), c({work: ga}))!;
      expect(e.merge({work: google})!.kept, hasLength(1));
    });

    test('a state is never taken for the country of the other', () {
      for (final (state, country) in [
        ('CA', 'Canada'),
        ('DE', 'Germany'),
        ('IN', 'India'),
        ('Georgia', 'Georgia'),
      ]) {
        final a = us('1 Elm St', 'Troy', region: state, country: null);
        final lump = us('1 Elm St, Troy, $state', '', country: null);
        final b = us('1 Elm St', 'Troy', country: country);
        for (final g in [a, lump]) {
          final d = draft(c({work: g}), c({work: b}))!;
          for (final pick in [google, graph]) {
            expect(d.merge({work: pick})!.kept, hasLength(1), reason: state);
          }
        }
      }
    });

    test('a country not the United States only after other words, and only '
        'by its own name', () {
      void apart(ContactAddress a, ContactAddress b) {
        final d = draft(c({work: a}), c({work: b}))!;
        expect(d.merge({work: google})!.kept, hasLength(1));
      }

      ContactAddress uk(String street, {String? city, String? region}) =>
          ContactAddress.of(
            street: street,
            city: city,
            region: region,
            country: 'United Kingdom',
          )!;
      apart(
        uk('1 High St', city: 'Newport', region: 'England'),
        uk('1 High St', city: 'Newport', region: 'Wales'),
      );
      apart(
        uk('1 High St', city: 'Newport'),
        uk('1 High St, Newport, Wales'),
      );
      apart(
        ContactAddress.of(street: '1 Elm St', country: 'Lebanon')!,
        ContactAddress.of(street: '1 Elm St', city: 'Lebanon')!,
      );
      apart(
        ContactAddress.of(street: '1 Elm St', country: 'Panama')!,
        ContactAddress.of(
          street: '1 Elm St',
          city: 'Panama',
          country: 'Panama',
        )!,
      );
      for (final said in ['UK', 'United Kingdom']) {
        clean(
          work,
          uk('1 High St', city: 'Newport'),
          ContactAddress.of(street: '1 High St, Newport, $said')!,
        );
      }
      clean(
        work,
        ContactAddress.of(
          street: '5 Dizengoff St',
          city: 'Tel Aviv',
          country: 'Israel',
        )!,
        ContactAddress.of(street: '5 Dizengoff St', city: 'Tel Aviv, Israel')!,
      );
    });

    test('a run of words may stand elsewhere, but numbers not trade places',
        () {
      ContactAddress at(String street) => us(street, 'Troy, NY 12180');
      void same(String a, String b) => clean(work, at(a), at(b));
      void other(String a, String b) {
        final d = draft(c({work: at(a)}), c({work: at(b)}))!;
        expect(d.merge({work: google})!.kept, hasLength(1), reason: '$a / $b');
        expect(d.merge({work: graph})!.kept, hasLength(1), reason: '$a / $b');
      }

      same('Suite 150 6800 Elm Way', '6800 Elm Way, Suite 150');
      same('Building #8 Page & Hill Ave', 'Page & Hill Ave, Building #8');
      same('555-010-22 00, 34 W. Elm Pike Ext1012',
          '34 W. Elm Pike, Ext1012, 555-010-22 00');
      other('12 Oak St Apt 3', '3 Oak St Apt 12');
      other('Apt 3, 12 Oak St', 'Apt 12, 3 Oak St');
      other('North Oak St East', 'East Oak St North');
      other('1 Oak St Bldg 1 Apt 2', '2 Oak St Bldg 1 Apt 1');
      other('12 East Elm St, Apt 3 East', '3 East Elm St, Apt 12 East');
      other('555-1000 Ext12, 556-2000 Ext34', '555-1000 Ext34, 556-2000 Ext12');
      // The same word twice is no matter where nothing moved.
      same('12 East Elm St, Apt 3 East', '12 East Elm St Apt 3 East');
    });

    test('a word more, or a country the other lacks, is still kept', () {
      final flat = us('1 Elm St Flat 2', 'Troy, NY 12180');
      final d = draft(c({work: split}), c({work: flat}))!;
      expect(d.merge({work: google})!.kept, hasLength(1));
      final bare = us('1 Elm St', 'Troy', region: 'NY', zip: '12180',
          country: null);
      expect(clean(work, bare, lump).google.address(work), lump);
      final e = draft(c({work: bare}), c({work: lump}))!;
      expect(e.merge({work: google})!.kept, hasLength(1));
      final other = us('1 Elm St', 'Troy, NY 12180', country: 'Canada');
      expect(suggested(work, split, other), isNull);
    });

    test('a name: the one better split, with no nickname', () {
      const f = ContactField.name;
      final parts =
          ContactName.of(given: 'Mark', middle: 'W.', family: 'Cole')!;
      final lump = ContactName.of(given: 'Mark W.', family: 'Cole')!;
      expect(clean(f, lump, parts).google[f], parts);
      expect(clean(f, parts, lump).graph[f], parts);
      // In another order it is another name.
      final james = ContactName.of(given: 'James', family: 'John')!;
      final john = ContactName.of(given: 'John', family: 'James')!;
      expect(suggested(f, james, john), isNull);
    });
  });

  group('the fuller value is suggested', () {
    test('of a job title or company: the one with all the other says', () {
      expect(suggested(ContactField.jobTitle, 'Buyer', 'Head buyer'), graph);
      expect(suggested(ContactField.jobTitle, 'Head Buyer', 'buyer'), google);
      expect(suggested(ContactField.company, 'Hadco', 'Hadco, Inc.'), graph);
      expect(suggested(ContactField.jobTitle, 'Sales manager', 'Buyer'), null);
      // Words, not letters; together, and in order.
      expect(suggested(ContactField.jobTitle, 'Buy', 'Buyer'), null);
      expect(suggested(ContactField.company, 'A C', 'A B C'), null);
      expect(suggested(ContactField.company, '\u05d3\u05e0\u05d4',
          '\u05d3\u05e0\u05d4 \u05dc\u05d5\u05d9'), graph);
    });

    test('of a name or an address: part by part', () {
      ContactName name(String given, {String? middle, String? prefix}) =>
          ContactName.of(
            given: given,
            middle: middle,
            family: 'Cole',
            prefix: prefix,
          )!;
      const f = ContactField.name;
      expect(suggested(f, name('Ann'), name('Ann', middle: 'Marie')), graph);
      expect(suggested(f, name('Ann', prefix: 'Dr.'), name('Ann')), google);
      expect(suggested(f, name('Bob'), name('Robert')), null);
      expect(
        suggested(f, name('Ann', middle: 'M'), name('Ann', prefix: 'Dr')),
        null,
      );
      const home = ContactField.homeAddress;
      expect(
        suggested(home, address('1 Elm St', city: 'Troy'),
            address('1 Elm St', city: 'Troy', zip: '12180')),
        graph,
      );
      expect(
        suggested(home, address('1 Elm St', zip: '12180'),
            address('1 Elm St', city: 'Troy')),
        null,
      );
    });

    test('never of a phone or a web page', () {
      expect(
        suggested(ContactField.mobile, '+1 202 555 0100', '+1 202 555 0111'),
        null,
      );
    });

    test('else that of the contact edited last, when both edits are known',
        () {
      final early = DateTime.utc(2026, 1);
      final late = DateTime.utc(2026, 6);
      final g = c({ContactField.company: 'Acme'});
      final h = c({ContactField.company: 'Bolt'});
      ContactPick? by(DateTime? gAt, DateTime? hAt) =>
          draft(g, h, gAt: gAt, hAt: hAt)!.suggested(ContactField.company);
      expect(by(late, early), google);
      expect(by(early, late), graph);
      expect(by(early, early), null);
      expect(by(late, null), null);
      expect(by(null, late), null);
      // The fuller one still wins over the newer.
      expect(
        draft(g, c({ContactField.company: 'Acme Corp'}), gAt: late, hAt: early)!
            .suggested(ContactField.company),
        graph,
      );
    });

    test('a birthday with a year over one without, the only one to pick; '
        'two without are not merged', () {
      const f = ContactField.birthday;
      const may = ContactBirthday(month: 5, day: 3);
      const june = ContactBirthday(year: 1970, month: 6, day: 3);
      final d = draft(c({f: may}), c({f: june}))!;
      expect(d.options(f), [graph]);
      expect(d.suggested(f), graph);
      expect(d.merge({f: google}), isNull);
      expect(notes(d.merge({f: graph})!.google), 'Other birthday: --05-03');
      expect(
        draft(c({f: may}), c({f: const ContactBirthday(month: 6, day: 3)})),
        isNull,
      );
      final more = draft(
        c({f: may, ContactField.company: 'A'}),
        c({
          f: const ContactBirthday(month: 6, day: 3),
          ContactField.company: 'B',
        }),
      )!;
      expect(more.left, [f]);
      expect(more.merge({ContactField.company: google})!.left, [f]);
    });
  });

  test('only details that differ still are asked about, and lists never', () {
    final g = c({
      ContactField.company: 'Acme',
      ContactField.jobTitle: 'Buyer',
      ContactField.nickname: 'Annie',
      ContactField.emails: ['a@x.com'],
    });
    final h = c({
      ContactField.company: 'ACME',
      ContactField.jobTitle: 'Clerk',
      ContactField.emails: ['b@x.com'],
    });
    expect(draft(g, h)!.fields, [ContactField.jobTitle]);
    expect(draft(g, g), isNull);
    expect(draft(g, h)!.merge(const {}), isNull, reason: 'nothing picked');
    expect(draft(g, h)!.filled({ContactField.company: google}), isEmpty);
  });

  group('the value not picked is kept', () {
    const mobile = ContactField.mobile;
    const homes = ContactField.homePhones;
    const works = ContactField.workPhones;
    const one = '+1 202 555 0100';
    const two = '+1 202 555 0111';

    ContactMerge merged(
      Map<ContactField, Object?> g,
      Map<ContactField, Object?> h, [
      Map<ContactField, ContactPick> picks = const {},
    ]) {
      final d = draft(c(g), c(h))!;
      return d.merge({for (final f in d.fields) f: google, ...picks})!;
    }

    test('a mobile as a home phone on both sides, each keeping its own', () {
      final m = merged(
        {mobile: one, homes: ['+1 202 555 0122']},
        {mobile: two, homes: ['+1 202 555 0122']},
      );
      for (final side in [m.google, m.graph]) {
        expect(side.text(mobile), one);
        expect(side.list(homes), ['+1 202 555 0122', two]);
        expect(notes(side), isNull);
      }
      expect(m.kept.single.place, homes);
    });

    test('the homes full, as a work phone; both full, in the notes', () {
      final full = ['+1 202 555 0122', '+1 202 555 0133'];
      var m = merged({mobile: one, homes: full}, {mobile: two, homes: full});
      expect(m.graph.list(works), [two]);
      m = merged(
        {mobile: one, homes: full, works: ['+1 202 555 0144']},
        // Together the two sides hold two work phones: no room.
        {mobile: two, homes: full, works: ['+1 202 555 0155']},
      );
      expect(m.graph.list(works), ['+1 202 555 0155']);
      expect(notes(m.google), 'Other mobile: $two');
      expect(notes(m.graph), 'Other mobile: $two');
    });

    test('a mobile already among the phones is not kept twice', () {
      final m = merged(
        {mobile: one, works: ['(202) 555-0111']},
        {mobile: two, works: ['(202) 555-0111']},
      );
      expect(m.kept, isEmpty);
      expect(m.google.list(works), ['(202) 555-0111']);
      expect(m.google[homes], isNull);
      expect(notes(m.google), isNull);
    });

    test('a number held twice takes two of Outlook\'s places', () {
      final m = merged(
        {mobile: one, homes: ['+1 202 555 0122']},
        {mobile: two, homes: ['+1 202 555 0122', '(202) 555-0122']},
      );
      expect(m.kept.single.place, works);
      expect(m.graph.list(works), [two]);
    });

    test('a mobile one side alone has among its phones goes to the other '
        'too', () {
      final m = merged(
        {mobile: one},
        {mobile: two, homes: [two]},
      );
      expect(m.google.list(homes), [two]);
      expect(m.graph.list(homes), [two]);
    });

    test('an address in Other address, the second in the notes', () {
      final m = merged(
        {
          ContactField.homeAddress: address('1 Elm St'),
          ContactField.workAddress: address('2 Oak St'),
        },
        {
          ContactField.homeAddress: address('3 Ash St', city: 'Troy'),
          ContactField.workAddress: address('4 Fir St'),
        },
      );
      expect(m.graph.address(ContactField.homeAddress)!.street, '1 Elm St');
      expect(m.google.address(ContactField.otherAddress)!.street, '3 Ash St');
      expect(m.graph.address(ContactField.otherAddress)!.city, 'Troy');
      expect(notes(m.graph), 'Other work address: 4 Fir St');
    });

    test('an Other address there already on one side is not written over', () {
      final m = merged(
        {
          ContactField.homeAddress: address('1 Elm St'),
          ContactField.otherAddress: address('9 Pine St'),
        },
        {ContactField.homeAddress: address('3 Ash St')},
      );
      expect(m.google[ContactField.otherAddress], isNull, reason: 'untouched');
      expect(m.fields, isNot(contains(ContactField.otherAddress)));
      expect(notes(m.graph), 'Other home address: 3 Ash St');
    });

    test('a name as the nickname, the given name alone where only it '
        'differs; the nickname taken, in the notes', () {
      ContactName name(String given, String family) =>
          ContactName.of(given: given, family: family)!;
      const f = ContactField.name;
      const nick = ContactField.nickname;
      var m = merged({f: name('Robert', 'Cole')}, {f: name('Bob', 'Cole')});
      expect(m.google.text(nick), 'Bob');
      m = merged({f: name('Ann', 'Cole')}, {f: name('Ann', 'Levi')});
      expect(m.graph.text(nick), 'Ann Levi');
      m = merged(
        {f: name('Robert', 'Cole'), nick: 'Robbie'},
        {f: name('Bob', 'Cole'), nick: 'Robbie'},
      );
      expect(m.graph[nick], isNull, reason: 'untouched');
      expect(notes(m.google), 'Other name: Bob Cole');
      // Its title, suffix and how it is said are kept with it.
      m = merged(
        {f: name('Robert', 'Cole')},
        {
          f: ContactName.of(
            given: 'Bob',
            family: 'Cole',
            prefix: 'Dr.',
            suffix: 'Jr.',
            phoneticFamily: 'Kohl',
          ),
        },
      );
      expect(m.google.text(nick), 'Dr. Bob Cole Jr.');
      expect(notes(m.google), 'Other name, as said: Kohl');
      // All but how it is said there already: no nickname of the same name.
      m = merged(
        {f: name('Ann', 'Cole')},
        {
          f: ContactName.of(given: 'Ann', family: 'Cole', phoneticGiven: 'An'),
        },
      );
      expect(m.google[nick], isNull);
      expect(notes(m.google), 'Other name, as said: An');
    });

    test('a job title and company on one line, the rest each on its own, '
        'under the notes there', () {
      final m = merged(
        {
          ContactField.company: 'Acme',
          ContactField.jobTitle: 'Clerk',
          ContactField.spouse: 'Dan',
          ContactField.notes: const ContactNotes('Likes golf'),
        },
        {
          ContactField.company: 'Hadco Metal',
          ContactField.jobTitle: 'Buyer',
          ContactField.spouse: 'Lee',
          ContactField.notes: const ContactNotes('Likes golf'),
        },
      );
      expect(
        notes(m.google),
        'Likes golf\nAlso: Buyer, Hadco Metal\nOther spouse: Lee',
      );
      expect(m.graph.notes, m.google.notes);
    });

    test('but not where the one picked says all of it', () {
      const f = ContactField.jobTitle;
      expect(merged({f: 'Head buyer'}, {f: 'Buyer'}).kept, isEmpty);
      // Picked the other way round, the fuller one is kept.
      expect(
        notes(merged({f: 'Buyer'}, {f: 'Head buyer'}).graph),
        'Also: Head buyer',
      );
    });

    test('and never as a line the notes have already', () {
      const f = ContactField.spouse;
      const n = ContactNotes('Other spouse: lee');
      final m = merged(
        {f: 'Dan', ContactField.notes: n},
        {f: 'Lee', ContactField.notes: n},
      );
      expect(notes(m.google), 'Other spouse: lee');
    });

    test('notes left different before each get the line under their own', () {
      final d = ContactMergeDraft.of(
        google: c({
          ContactField.company: 'Acme',
          ContactField.notes: const ContactNotes('G'),
        }),
        graph: c({
          ContactField.company: 'Bolt',
          ContactField.notes: const ContactNotes('H'),
        }),
        differing: [ContactField.company],
        normaliser: norm,
      )!;
      final m = d.merge({ContactField.company: google})!;
      expect(notes(m.google), 'G\nAlso: Bolt');
      expect(notes(m.graph), 'H\nAlso: Bolt');
    });
  });

  group('notes', () {
    const f = ContactField.notes;
    ContactMerge of(
      String g,
      String h, {
      ContactPick pick = both,
      bool html = false,
    }) =>
        draft(c({f: ContactNotes(g, html: html)}), c({f: ContactNotes(h)}))!
            .merge({f: pick})!;

    test("are joined unless Ron says otherwise: Gmail's, then what Hadco's "
        'add', () {
      expect(suggested(f, const ContactNotes('a'), const ContactNotes('b')),
          both);
      final m = of(
        'Met at the fair\nLikes golf',
        'likes  golf\r\nPrefers email\r\n\r\nTwo dogs',
      );
      const joined = 'Met at the fair\nLikes golf\n\nPrefers email\n\nTwo dogs';
      expect(notes(m.google), joined);
      expect(notes(m.graph), joined);
    });

    test('one holding the other line for line is taken as it stands', () {
      expect(notes(of('B', 'A\nB\nC').google), 'A\nB\nC');
      final html = of('<p>A</p><p>B</p>', 'B', html: true).google.notes!;
      expect(html.html, isTrue, reason: "Gmail's own is not rewritten");
    });

    test("one side's picked replace the other's", () {
      expect(notes(of('A', 'B', pick: graph).google), 'B');
      expect(notes(of('A', 'B', pick: google).graph), 'A');
    });
  });

  group('an approved merge', () {
    final g = c({ContactField.company: 'Acme', ContactField.nickname: 'An'});
    final h = c({ContactField.company: 'Bolt', ContactField.nickname: 'An'});
    final d = draft(g, h)!;
    final m = d.merge({ContactField.company: google})!;

    test('stands while each side is as it was seen, or as it makes it', () {
      bool stands(SyncedContact gNow, SyncedContact hNow) =>
          m.standsOn(gNow, hNow, norm);
      expect(stands(g, h), isTrue);
      final hMade = h
          .withValue(ContactField.company, 'Acme')
          .withValue(ContactField.notes, m.graph.notes);
      expect(stands(g, hMade), isTrue, reason: 'stopped half way');
      // A detail it has nothing to do with may change.
      expect(stands(g.withValue(ContactField.nickname, 'X'), h), isTrue);
      expect(stands(g.withValue(ContactField.company, 'Core'), h), isFalse);
      expect(
        stands(g, h.withValue(ContactField.notes, const ContactNotes('new'))),
        isFalse,
        reason: 'notes written since would be lost',
      );
    });

    test('comes back whole from JSON, and not at all when cut', () {
      final json = jsonDecode(jsonEncode(m.toJson())) as Map<String, Object?>;
      final back = ContactMerge.fromJson(json)!;
      expect(back.fields, m.fields);
      expect(back.differing, m.differing);
      expect(back.google, m.google);
      expect(back.graph, m.graph);
      expect(back.googleSeen, m.googleSeen);
      expect(back.graphSeen, m.graphSeen);
      for (final key in json.keys) {
        expect(ContactMerge.fromJson({...json}..remove(key)), isNull);
      }
      expect(
        ContactMerge.fromJson({
          ...json,
          'fields': ['company', 'fax'],
        }),
        isNull,
      );
    });

    test("a draft's version is of its two contacts, and holds no value", () {
      expect(d.version, hasLength(16));
      expect(draft(g, h, gAt: DateTime.utc(2026))!.version, d.version);
      expect(
        draft(g.withValue(ContactField.nickname, 'B'), h)!.version,
        isNot(d.version),
      );
      expect('$d $m ${m.kept}', isNot(contains('Bolt')));
    });
  });
}

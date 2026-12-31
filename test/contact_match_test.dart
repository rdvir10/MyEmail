import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/domain/contact_match.dart';
import 'package:myemail/domain/synced_contact.dart';

void main() {
  final norm = ContactNormaliser(region: 'US');

  SyncedContact person(
    String? given,
    String? family, {
    String? suffix,
    List<String>? emails,
    String? mobile,
    Map<ContactField, Object?> more = const {},
  }) => SyncedContact({
    ContactField.name: ContactName.of(
      given: given,
      family: family,
      suffix: suffix,
    ),
    ContactField.emails: emails,
    ContactField.mobile: mobile,
    ...more,
  });

  ContactMatch match(SyncedContact a, SyncedContact b) =>
      ContactMatch.of(a, b, norm);

  group('likely', () {
    test('the same full name with nothing against it', () {
      expect(match(person('Ann', 'Cole'), person('ann', 'COLE')).likely, isTrue);
      expect(
        match(
          person('Ann', 'Cole', mobile: '202 555 0100'),
          person('Ann', 'Cole', emails: ['ann@x.example']),
        ).likely,
        isTrue,
      );
    });

    test('a first name alone is not, until an email or a number says so', () {
      expect(match(person('Pat', null), person('Pat', null)).likely, isFalse);
      expect(
        match(
          person('Pat', null, mobile: '(202) 555-0100'),
          person(
            'Pat',
            null,
            more: {
              ContactField.workPhones: ['+1 202 555 0100'],
            },
          ),
        ).likely,
        isTrue,
      );
    });

    test('a family email under another name is not', () {
      final m = match(
        person('Ann', 'Cole', emails: ['home@x.example']),
        person('Bob', 'Cole', emails: ['home@x.example']),
      );
      expect(m.likely, isFalse);
      expect(m.sameName, isFalse);
      expect(m.common, ['home@x.example']);
    });

    test('one name with other emails or numbers may be two people', () {
      expect(
        match(
          person('Ann', 'Cole', emails: ['a@x.example']),
          person('Ann', 'Cole', emails: ['b@x.example']),
        ).likely,
        isFalse,
      );
      expect(
        match(
          person('Ann', 'Cole', mobile: '202 555 0100'),
          person('Ann', 'Cole', mobile: '202 555 0111'),
        ).likely,
        isFalse,
      );
    });

    test('a father and son, or two birthdays, are not', () {
      expect(
        match(
          person('Ann', 'Cole', suffix: 'Jr', emails: ['a@x.example']),
          person('Ann', 'Cole', suffix: 'Sr', emails: ['a@x.example']),
        ).likely,
        isFalse,
      );
      expect(
        match(
          person(
            'Ann',
            'Cole',
            emails: ['a@x.example'],
            more: {ContactField.birthday: const ContactBirthday(month: 1, day: 2, year: 1970)},
          ),
          person(
            'Ann',
            'Cole',
            emails: ['a@x.example'],
            more: {ContactField.birthday: const ContactBirthday(month: 3, day: 4, year: 1999)},
          ),
        ).likely,
        isFalse,
      );
    });
  });

  test('says what only the first holds, and what the two hold differently', () {
    final m = match(
      person(
        'Ann',
        'Cole',
        emails: ['ann@x.example', 'ann@work.example'],
        mobile: '202 555 0100',
        more: {
          ContactField.company: 'Acme',
          ContactField.jobTitle: 'Buyer',
        },
      ),
      person(
        'Ann',
        'Cole',
        emails: ['ANN@x.example'],
        more: {
          ContactField.company: 'Bolt',
          ContactField.homePhones: ['+1 202 555 0100'],
        },
      ),
    );
    expect(m.common, ['ann@x.example', '202 555 0100']);
    expect(m.adds, [
      (ContactField.emails, 'ann@work.example'),
      (ContactField.jobTitle, 'Buyer'),
    ]);
    expect(m.differs, [(ContactField.company, 'Acme', 'Bolt')]);
  });

  test('the version changes with either contact, and names no value', () {
    final a = person('Ann', 'Cole', emails: ['ann@x.example']);
    final b = person('Ann', 'Cole');
    final v = match(a, b).version;
    expect(match(a, b).version, v);
    expect(
      match(a, b.withValue(ContactField.company, 'Acme')).version,
      isNot(v),
    );
    expect(match(b, a).version, isNot(v));
    expect(v, matches(RegExp(r'^[0-9a-f]{16}$')));
  });
}

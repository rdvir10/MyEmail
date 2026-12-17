import 'package:flutter_test/flutter_test.dart';
import 'package:myemail/domain/own_words.dart';

/// What the car reads out of a message: its own words, and none of the
/// mail quoted under them. The samples are shaped as each mail program
/// writes a reply or a forward.
void main() {
  group('a reply as Gmail writes it', () {
    test('in plain text, its "On … wrote:" line folded in two', () {
      final own = ownWords(
        text: 'Sounds good, see you then.\n'
            '\n'
            'On Thu, Oct 22, 2026 at 10:00 AM Dana Levi <dana@example.com>\n'
            'wrote:\n'
            '\n'
            '> Can we meet on Tuesday?\n'
            '>\n'
            '> Dana\n',
      );
      expect(own.text, 'Sounds good, see you then.');
      expect(own.history, isTrue);
      expect(own.forwarded, isFalse);
    });

    test('in HTML, where the quote is a blockquote', () {
      final own = ownWords(
        text: 'not read where there is HTML',
        html: '<div dir="ltr">Sounds good, see you then.</div><br>'
            '<div class="gmail_quote gmail_quote_container">'
            '<div dir="ltr" class="gmail_attr">On Thu, Oct 22, 2026 at '
            '10:00\u202FAM Dana Levi &lt;<a href="mailto:dana@example.com">'
            'dana@example.com</a>&gt; wrote:<br></div>'
            '<blockquote class="gmail_quote" style="margin:0px 0px 0px '
            '0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex">'
            '<div dir="ltr">Can we meet on Tuesday?<div><br></div>'
            '<div>Dana</div></div></blockquote></div>',
      );
      expect(own.text, 'Sounds good, see you then.');
      expect(own.history, isTrue);
    });

    test('answered point by point: the answers stay, the points go', () {
      final own = ownWords(
        text: '',
        html: '<div dir="ltr">Answers below.</div><br>'
            '<div class="gmail_quote"><div dir="ltr" class="gmail_attr">'
            'On Thu, Oct 22, 2026 at 10:00 AM Dana Levi '
            '&lt;dana@example.com&gt; wrote:<br></div>'
            '<blockquote class="gmail_quote"><div>Can we meet on Tuesday?'
            '</div></blockquote><div>Yes, at ten.</div>'
            '<blockquote class="gmail_quote"><div>Shall I book the room?'
            '</div></blockquote><div>Please do.</div></div>',
      );
      expect(own.text, 'Answers below.\n\nYes, at ten.\nPlease do.');
    });

    test('in Hebrew, its line wrapped in marks of direction', () {
      final own = ownWords(
        text: 'נשמע טוב, נתראה.\n'
            '\n'
            '\u202Bבתאריך יום ה׳, 22 באוק׳ 2026 ב-10:00 מאת \u202ADana Levi'
            '\u202C\u200F <\u202Adana@example.com\u202C\u200F>:\u202C\n'
            '\n'
            '> אפשר להיפגש ביום שלישי?\n',
      );
      expect(own.text, 'נשמע טוב, נתראה.');
      expect(own.history, isTrue);
    });
  });

  group('a reply as Outlook writes it', () {
    test('in plain text: everything from its header block down goes', () {
      final own = ownWords(
        text: 'Done, attached.\n'
            '\n'
            'From: Dana Levi <dana@example.com>\n'
            'Sent: Thursday, October 22, 2026 10:00 AM\n'
            'To: Ron <ron@example.com>\n'
            'Subject: Numbers\n'
            '\n'
            'Can you send the numbers?\n',
      );
      expect(own.text, 'Done, attached.');
      expect(own.history, isTrue);
    });

    test('for Windows, in HTML: from the rule over the headers down, in '
        'whatever language the headers are', () {
      String reply(String from, String sent) =>
          '<html><head><style>p.MsoNormal{margin:0}</style></head>'
          '<body lang="EN-US"><div class="WordSection1">'
          '<p class="MsoNormal">Done, attached.<o:p></o:p></p>'
          '<p class="MsoNormal"><o:p>&nbsp;</o:p></p>'
          '<p class="MsoNormal">Ron<o:p></o:p></p>'
          '<div><div style="border:none;border-top:solid #E1E1E1 1.0pt;'
          'padding:3.0pt 0in 0in 0in"><p class="MsoNormal"><b>$from:</b> '
          'Dana Levi &lt;dana@example.com&gt; <br><b>$sent:</b> Thursday, '
          'October 22, 2026 10:00 AM<br><b>To:</b> Ron<br><b>Subject:</b> '
          'Numbers<o:p></o:p></p></div></div>'
          '<p class="MsoNormal">Can you send the numbers?<o:p></o:p></p>'
          '</div></body></html>';
      expect(ownWords(text: '', html: reply('From', 'Sent')).text,
          'Done, attached.\n\nRon');
      // Swedish, which the plain-text rule does not know.
      final swedish = ownWords(text: '', html: reply('Från', 'Skickat'));
      expect(swedish.text, 'Done, attached.\n\nRon');
      expect(swedish.history, isTrue);
    });

    test('on the web: from where it starts the earlier mail', () {
      final own = ownWords(
        text: '',
        html: '<div class="elementToProof" style="font-family:Aptos">'
            'Thanks, got it.</div><div id="appendonsend"></div>'
            '<hr style="display:inline-block;width:98%" tabindex="-1">'
            '<div id="divRplyFwdMsg" dir="ltr"><font face="Calibri" '
            'style="font-size:11pt" color="#000000"><b>From:</b> Dana Levi '
            '&lt;dana@example.com&gt;<br><b>Sent:</b> Thursday, October 22, '
            '2026 10:00<br><b>To:</b> Ron<br><b>Subject:</b> Numbers</font>'
            '<div>&nbsp;</div></div><div>Here are the numbers.</div>',
      );
      expect(own.text, 'Thanks, got it.');
      expect(own.history, isTrue);
    });

    test('on the web and on a phone with headers in a language not known '
        'here: by the name Outlook gives the place', () {
      // Swedish again. Nothing in the words says where the earlier mail
      // starts; the id on the element does.
      String reply(String start) => '<div>Tack, jag har den.</div>$start'
          '<b>Från:</b> Dana Levi &lt;dana@example.com&gt;<br>'
          '<b>Skickat:</b> den 22 oktober 2026 10:00<br><b>Till:</b> Ron<br>'
          '<b>Ämne:</b> Siffror<div>&nbsp;</div></div>'
          '<div>Här är siffrorna.</div>';
      for (final start in [
        '<hr tabindex="-1"><div id="divRplyFwdMsg" dir="ltr">',
        // As it is once another Outlook has passed it on.
        '<hr tabindex="-1"><div id="x_divRplyFwdMsg" dir="ltr">',
        '<div id="appendonsend"></div><div dir="ltr">',
        '<div id="mail-editor-reference-message-container"><div>',
      ]) {
        final own = ownWords(text: '', html: reply(start));
        expect(own.text, 'Tack, jag har den.', reason: start);
        expect(own.history, isTrue, reason: start);
      }
    });

    test('in plain text made from its HTML, the bold headers in asterisks',
        () {
      final own = ownWords(
        text: 'Thanks, got it.\n'
            '\n'
            '*From:* Dana Levi <dana@example.com>\n'
            '*Sent:* Thursday, October 22, 2026 10:00 AM\n'
            '*To:* Ron <ron@example.com>\n'
            '*Subject:* Numbers\n'
            '\n'
            'Here are the numbers.\n',
      );
      expect(own.text, 'Thanks, got it.');
      expect(own.history, isTrue);
    });

    test('on a phone, in HTML: its "Get Outlook for Android" goes too', () {
      final own = ownWords(
        text: '',
        html: '<div dir="auto">On my way.</div>'
            '<div id="ms-outlook-mobile-signature"><div><br></div>Get '
            '<a href="https://aka.ms/AAb9ysg">Outlook for Android</a></div>'
            '<hr style="display:inline-block;width:98%" tabindex="-1">'
            '<div id="divRplyFwdMsg" dir="ltr"><font face="Calibri, '
            'sans-serif" style="font-size:11pt" color="#000000"><b>From:</b> '
            'Dana Levi &lt;dana@example.com&gt;<br><b>Sent:</b> Thursday, '
            'October 22, 2026 10:00:15 AM<br><b>To:</b> Ron<br>'
            '<b>Subject:</b> Where are you?</font><div>&nbsp;</div></div>'
            'Where are you?',
      );
      expect(own.text, 'On my way.');
    });

    test('on a phone, in plain text: the row of underscores goes too', () {
      final own = ownWords(
        text: 'On my way.\n'
            '\n'
            'Get Outlook for Android<https://aka.ms/AAb9ysg>\n'
            '________________________________\n'
            'From: Dana Levi <dana@example.com>\n'
            'Sent: Thursday, October 22, 2026 10:00:15 AM\n'
            'To: Ron <ron@example.com>\n'
            'Subject: Where are you?\n'
            '\n'
            'Where are you?\n',
      );
      expect(own.text, 'On my way.');
    });

    test('in Hebrew', () {
      final own = ownWords(
        text: 'מצורף.\n'
            '\n'
            'מאת: Dana Levi <dana@example.com>\n'
            'נשלח: יום חמישי 22 אוקטובר 2026 10:00\n'
            'אל: Ron\n'
            'נושא: מספרים\n'
            '\n'
            'אפשר לשלוח את המספרים?\n',
      );
      expect(own.text, 'מצורף.');
    });

    test('with -----Original Message-----', () {
      final own = ownWords(
        text: 'Approved.\n'
            '\n'
            '-----Original Message-----\n'
            'From: Dana Levi\n'
            'Sent: Thursday\n'
            'Subject: Budget\n'
            '\n'
            'Please approve.\n',
      );
      expect(own.text, 'Approved.');
      expect(own.history, isTrue);
      expect(own.forwarded, isFalse);
    });
  });

  group('other programs', () {
    test("MyEmail's own reply", () {
      final own = ownWords(
        text: '',
        html: '<p>Fine by me.</p><div class="mailtree-quote">'
            '<div>On 22/10/2026 at 10:00, Dana Levi wrote:</div>'
            '<blockquote style="margin:4px 0 0 0;padding-left:12px;'
            'border-left:2px solid #ccc"><p>Is Tuesday fine?</p>'
            '</blockquote></div>',
      );
      expect(own.text, 'Fine by me.');
    });

    test('Apple Mail, whose "On … wrote:" is inside the quote', () {
      final own = ownWords(
        text: '',
        html: '<div>Sure.</div><div><br><blockquote type="cite">'
            '<div>On 22 Oct 2026, at 10:00, Dana Levi '
            '&lt;dana@example.com&gt; wrote:</div><br>'
            '<div>Is Tuesday fine?</div></blockquote></div>',
      );
      expect(own.text, 'Sure.');
      expect(own.history, isTrue);
    });

    test('an answer written under the quote', () {
      final own = ownWords(
        text: 'On 22/10/2026 10:00, Dana Levi wrote:\n'
            '> Is Tuesday fine?\n'
            '\n'
            'Yes, Tuesday is fine.\n',
      );
      expect(own.text, 'Yes, Tuesday is fine.');
    });

    test('HTML already read as text, its quote with no marks: everything '
        'under the "On … wrote:" line goes', () {
      final own = ownWords(
        text: 'Sounds good.\n'
            '\n'
            'On Thu, 22 Oct 2026 at 10:00, Dana Levi <dana@example.com> '
            'wrote:\n'
            'Can we meet on Tuesday?\n',
      );
      expect(own.text, 'Sounds good.');
    });
  });

  group('a message passed on', () {
    const gmailForward = '<div dir="ltr"><br><br>'
        '<div class="gmail_quote gmail_quote_container">'
        '<div dir="ltr" class="gmail_attr">---------- Forwarded message '
        '---------<br>From: <strong class="gmail_sendername" dir="auto">'
        'Dana Levi</strong> <span dir="auto">&lt;<a '
        'href="mailto:dana@example.com">dana@example.com</a>&gt;</span><br>'
        'Date: Thu, Oct 22, 2026 at 10:00 AM<br>Subject: Numbers<br>'
        'To: Ron &lt;ron@example.com&gt;<br></div><br><br>'
        '<div dir="ltr">Here are the numbers.</div></div></div>';

    test('from Gmail with nothing written above it says so', () {
      final own = ownWords(text: '', html: gmailForward);
      expect(own.text, isEmpty);
      expect(own.forwarded, isTrue);
      expect(
        wordsForCar(subject: 'Fwd: Numbers', text: '', html: gmailForward),
        ['Fwd: Numbers\n\nA forwarded message, with nothing written above it.'],
      );
    });

    test('with a word above it: the word', () {
      final own = ownWords(
        text: 'FYI, for Monday.\n'
            '\n'
            '---------- Forwarded message ---------\n'
            'From: Dana Levi <dana@example.com>\n'
            'Date: Thu, Oct 22, 2026 at 10:00 AM\n'
            'Subject: Numbers\n'
            '\n'
            'Here are the numbers.\n',
      );
      expect(own.text, 'FYI, for Monday.');
      expect(own.forwarded, isTrue);
    });

    test('from Outlook, which marks it as it marks a reply: the subject '
        'says which', () {
      const body = '\n\n'
          'From: Dana Levi <dana@example.com>\n'
          'Sent: Thursday, October 22, 2026 10:00 AM\n'
          'To: Ron <ron@example.com>\n'
          'Subject: Numbers\n'
          '\n'
          'Here are the numbers.\n';
      expect(ownWords(text: body).text, isEmpty);
      expect(
        wordsForCar(subject: 'FW: Numbers', text: body),
        ['FW: Numbers\n\nA forwarded message, with nothing written above it.'],
      );
      expect(
        wordsForCar(subject: 'RE: Numbers', text: body),
        [
          'RE: Numbers\n\nNothing new is written in this message, only the '
              'earlier ones.',
        ],
      );
    });
  });

  group('in HTML', () {
    test("Yahoo's and Proton's earlier mail, by the class they give it", () {
      for (final name in ['yahoo_quoted', 'protonmail_quote']) {
        final own = ownWords(
          text: '',
          html: '<div>Sounds good.</div><div class="$name">'
              '<div>Dana Levi schrieb am Donnerstag:</div>'
              '<div>Lunch on Friday?</div></div>',
        );
        expect(own.text, 'Sounds good.', reason: name);
        expect(own.history, isTrue, reason: name);
      }
    });

    test('what a newsletter hides is not read, nor its styles', () {
      final own = ownWords(
        text: '',
        html: '<html><head><style>p{color:red}</style></head><body>'
            '<div style="display:none;max-height:0">Hidden first line</div>'
            '<p>The sale starts on Friday.</p></body></html>',
      );
      expect(own.text, 'The sale starts on Friday.');
      expect(own.history, isFalse);
    });

    test('cells of a table are apart, and a line break is a line', () {
      final own = ownWords(
        text: '',
        html: '<table><tr><td>Total</td><td>120</td></tr></table>'
            '<div>First line<br>second line</div>',
      );
      expect(own.text, 'Total 120\nFirst line\nsecond line');
    });
  });

  group("the sender's own words are not taken for history", () {
    test('a message that begins "From:"', () {
      final own = ownWords(
        text: 'From: the desk of Dana\n'
            'Hello all,\n'
            'The office is closed on Friday.\n',
      );
      expect(own.text,
          'From: the desk of Dana\nHello all,\nThe office is closed on Friday.');
      expect(own.history, isFalse);
    });

    test('a sentence that ends "wrote:"', () {
      const text = 'On Friday we met, and this is what Dana wrote:\n'
          'we need more time.';
      expect(ownWords(text: text).text, text);
      expect(ownWords(text: text).history, isFalse);
    });

    test('a signature is theirs, and stays', () {
      const text = 'See you there.\n\n-- \nDana Levi\nHead of Numbers';
      expect(ownWords(text: text).text,
          'See you there.\n\n--\nDana Levi\nHead of Numbers');
    });
  });

  group('what the car reads out', () {
    test('the subject, then the words', () {
      expect(
        wordsForCar(subject: ' Lunch ', text: 'Noon at the usual place?'),
        ['Lunch\n\nNoon at the usual place?'],
      );
      expect(
        wordsForCar(subject: '  ', text: 'Noon?'),
        ['No subject\n\nNoon?'],
      );
    });

    test('only this message of a thread', () {
      expect(
        wordsForCar(
          subject: 'Re: Lunch',
          text: 'Noon it is.\n\nOn Thu, 22 Oct 2026 at 10:00, Dana Levi '
              '<dana@example.com> wrote:\n> Lunch on Friday?\n',
        ),
        ['Re: Lunch\n\nNoon it is.'],
      );
    });

    test('the few words the list has, where the body could not be had, '
        'ending as unfinished as they are', () {
      expect(
        wordsForCar(
          subject: 'Lunch',
          preview: 'Noon at the usual place, and bring the',
        ),
        ['Lunch\n\nNoon at the usual place, and bring the…'],
      );
      expect(wordsForCar(subject: 'Lunch', preview: 'Noon.'),
          ['Lunch\n\nNoon.']);
      expect(wordsForCar(subject: 'Lunch'), ['Lunch']);
    });

    test('and of those, not the history run into the same line', () {
      expect(
        wordsForCar(
          subject: 'Re: Lunch',
          preview: 'Noon it is. On Thu, 22 Oct 2026 at 10:00, Dana Levi '
              '<dana@example.com> wrote: > Lunch on Friday?',
        ),
        ['Re: Lunch\n\nNoon it is.'],
      );
      expect(
        wordsForCar(
          subject: 'RE: Numbers',
          preview: 'Done, attached. From: Dana Levi <dana@example.com> '
              'Sent: Thursday, October 22, 2026 10:00 AM To: Ron',
        ),
        ['RE: Numbers\n\nDone, attached.'],
      );
      expect(
        wordsForCar(
          subject: 'Fwd: Numbers',
          preview: '---------- Forwarded message --------- From: Dana Levi',
        ),
        ['Fwd: Numbers'],
      );
    });

    test('a message with no words says so', () {
      expect(wordsForCar(subject: 'Photo', text: ' \n'),
          ['Photo\n\nThis message has no text.']);
    });

    test('the address of a web page is "link"', () {
      expect(
        wordsForCar(
          subject: 'Report',
          text: 'It is at https://example.com/a/b?c=d&e=f and here '
              '<https://example.com/x>, or www.example.com/y today.',
        ),
        ['Report\n\nIt is at link and here , or link today.'],
      );
    });

    test('a long message goes in parts Android does not cut, each ending '
        'with a sentence', () {
      final text = [
        for (var i = 0; i < 60; i++) 'Sentence number $i is here.',
      ].join(' ');
      final parts = wordsForCar(subject: 'Long', text: text);
      expect(parts.length, 2);
      for (final part in parts) {
        expect(part.length, lessThanOrEqualTo(carPartLength));
        expect(part, endsWith('.'));
      }
      expect(parts.first.length, greaterThan(carPartLength - 40));
      expect(parts.join(' '), 'Long\n\n$text', reason: 'nothing is lost');
    });

    test('a very long one stops, and says there is more', () {
      final text = [
        for (var i = 0; i < 400; i++) 'Sentence number $i is here.',
      ].join(' ');
      final parts = wordsForCar(subject: 'Longer', text: text);
      expect(parts.length, carParts);
      for (final part in parts) {
        expect(part.length, lessThanOrEqualTo(carPartLength));
      }
      expect(parts.last, endsWith('here. … The rest is in MyEmail.'));
      expect(parts.first, startsWith('Longer\n\nSentence number 0 is here.'));
    });

    test('a part breaks at a paragraph where one ends in its second half',
        () {
      final first = 'a' * 700;
      // A sentence ends later, still inside the first part's room: the
      // paragraph is the better place to stop.
      final second = 'It starts here. ${'b' * 700}';
      expect(wordsForCar(subject: 'S', text: '$first\n\n$second'),
          ['S\n\n$first', second]);
    });

    test('words with no room between them are cut, but never inside a '
        'character', () {
      final parts = wordsForCar(subject: 'S', text: '😀' * 1200);
      expect(parts.length, 3);
      for (final part in parts) {
        expect(part.length, lessThanOrEqualTo(carPartLength));
        expect(part.codeUnitAt(part.length - 1) & 0xFC00, isNot(0xD800));
      }
      expect(parts.join(), 'S\n\n${'😀' * 1200}');
    });
  });
}

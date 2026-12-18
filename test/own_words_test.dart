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

    test('from Gmail with nothing written above it: the message passed '
        'on is read, and who it was from, not its other headers', () {
      final own = ownWords(text: '', html: gmailForward);
      expect(own.text, isEmpty);
      expect(own.forwarded, isTrue);
      expect(
        wordsForCar(subject: 'Fwd: Numbers', text: '', html: gmailForward),
        [
          'Fwd: Numbers\n\nForwarded message, from Dana Levi:\n'
              'Here are the numbers.',
        ],
      );
    });

    const withAWord = 'FYI, for Monday.\n'
        '\n'
        '---------- Forwarded message ---------\n'
        'From: Dana Levi <dana@example.com>\n'
        'Date: Thu, Oct 22, 2026 at 10:00 AM\n'
        'Subject: Numbers\n'
        'To: Ron <ron@example.com>, Avi <avi@example.com>,\n'
        ' Noa <noa@example.com>\n'
        '\n'
        'Here are the numbers.\n';

    test('with a word above it: the word, then the message passed on', () {
      final own = ownWords(text: withAWord);
      expect(own.text, 'FYI, for Monday.');
      expect(own.forwarded, isTrue);
      expect(wordsForCar(subject: 'Fwd: Numbers', text: withAWord), [
        'Fwd: Numbers\n\nFYI, for Monday.\n\n'
            'Forwarded message, from Dana Levi:\nHere are the numbers.',
      ]);
    });

    test('however much is written above it, a signature and a legal '
        'notice included, it is read after that', () {
      final above = 'FYI.\n\nRon Dvir\nHead of Things, Hadco\n\n'
          '${List.filled(60, 'confidential').join(' ')}';
      expect(
        wordsForCar(
          subject: 'Fwd: Numbers',
          text: withAWord.replaceFirst('FYI, for Monday.', above),
        ),
        [
          'Fwd: Numbers\n\n$above\n\n'
              'Forwarded message, from Dana Levi:\nHere are the numbers.',
        ],
      );
    });

    test('under a subject a mail server has tagged, and in Hebrew', () {
      const body = 'FYI\n'
          '\n'
          'From: Dana Levi <dana@example.com>\n'
          'Sent: Thursday, October 22, 2026 10:00 AM\n'
          'To: Ron <ron@example.com>\n'
          'Subject: Order\n'
          '\n'
          'Here is the order.\n';
      for (final subject in [
        '[EXTERNAL] FW: Order',
        'EXTERNAL: Fwd: Order',
        'העבר: Order',
        'מועבר: Order',
      ]) {
        expect(
          wordsForCar(subject: subject, text: body),
          [
            '$subject\n\nFYI\n\nForwarded message, from Dana Levi:\n'
                'Here is the order.',
          ],
          reason: subject,
        );
      }
    });

    test('a message passed on that begins with lines like headers of its '
        'own: only the mail program\'s headers are left out', () {
      const order = 'Order no: 12345\nCustomer: Hadco\n'
          'Quantity: 500 units\nDelivery: 3 January\n'
          'Thank you for your order.';
      String headers(String from, String subject) =>
          '<p class="MsoNormal"><b>$from:</b> The Shop &lt;shop@example.com'
          '&gt;<br><b>Sent:</b> Thursday, October 22, 2026 10:00 AM<br>'
          '<b>To:</b> Ron<br><b>$subject:</b> Your order<o:p></o:p></p>';
      const body = '<p class="MsoNormal">Order no: 12345</p>'
          '<p class="MsoNormal">Customer: Hadco</p>'
          '<p class="MsoNormal">Quantity: 500 units</p>'
          '<p class="MsoNormal">Delivery: 3 January</p>'
          '<p class="MsoNormal">Thank you for your order.</p>';
      const rule = 'border:none;border-top:solid #E1E1E1 1.0pt;'
          'padding:3.0pt 0in 0in 0in';
      // Outlook for Windows, where the headers are in the element it marks.
      expect(
        wordsForCar(
          subject: 'FW: Your order',
          text: '',
          html: '<div><div style="$rule">${headers('From', 'Subject')}'
              '</div></div>$body',
        ),
        ['FW: Your order\n\nForwarded message, from The Shop:\n$order'],
      );
      // The same in Swedish, where no header is known by its word.
      expect(
        wordsForCar(
          subject: 'FW: Your order',
          text: '',
          html: '<div><div style="$rule">${headers('Från', 'Ämne')}'
              '</div></div>$body',
        ),
        ['FW: Your order\n\nForwarded message:\n$order'],
      );
      // And with nothing marked: no empty line under the headers, so by
      // what comes after the subject.
      expect(
        wordsForCar(
          subject: 'FW: Your order',
          text: '',
          html: '<div>${headers('From', 'Subject')}</div>$body',
        ),
        ['FW: Your order\n\nForwarded message, from The Shop:\n$order'],
      );
      for (final first in ['Update: we shipped today.', 'Dear Dana:']) {
        expect(
          wordsForCar(
            subject: 'FW: Your order',
            text: '',
            html: '<div>${headers('From', 'Subject')}</div>'
                '<p>$first</p><p>More soon.</p>',
          ).single,
          endsWith('from The Shop:\n$first\nMore soon.'),
          reason: first,
        );
      }
    });

    test('its own history is left out, as this message\'s is', () {
      expect(
        wordsForCar(
          subject: 'Fwd: Numbers',
          text: '---------- Forwarded message ---------\n'
              'From: Dana Levi <dana@example.com>\n'
              'Date: Thu, Oct 22, 2026 at 10:00 AM\n'
              'Subject: Re: Numbers\n'
              'To: Ron <ron@example.com>\n'
              '\n'
              'Here they are.\n'
              '\n'
              'On Wed, 21 Oct 2026 at 09:00, Ron <ron@example.com> wrote:\n'
              '> Can you send the numbers?\n',
        ),
        ['Fwd: Numbers\n\nForwarded message, from Dana Levi:\nHere they are.'],
      );
    });

    test('passed on twice with nothing written either time: the message '
        'at the bottom of it', () {
      expect(
        wordsForCar(
          subject: 'Fwd: Fwd: Numbers',
          text: '---------- Forwarded message ---------\n'
              'From: Ron <ron@example.com>\n'
              'Date: Fri, Oct 23, 2026 at 9:00 AM\n'
              'Subject: Fwd: Numbers\n'
              'To: Avi <avi@example.com>\n'
              '\n'
              '\n'
              '---------- Forwarded message ---------\n'
              'From: Dana Levi <dana@example.com>\n'
              'Date: Thu, Oct 22, 2026 at 10:00 AM\n'
              'Subject: Numbers\n'
              'To: Ron <ron@example.com>\n'
              '\n'
              'Here are the numbers.\n',
        ),
        [
          'Fwd: Fwd: Numbers\n\nForwarded message, from Dana Levi:\n'
              'Here are the numbers.',
        ],
      );
    });

    test('from Apple Mail, which passes it on as a quote', () {
      expect(
        wordsForCar(
          subject: 'Fwd: Numbers',
          text: '',
          html: '<div>FYI</div><div><br><div>Begin forwarded message:</div>'
              '<br><blockquote type="cite"><div><b>From: </b>Dana Levi '
              '&lt;dana@example.com&gt;<br><b>Subject: </b><b>Numbers</b>'
              '<br><b>Date: </b>22 October 2026 at 10:00:00 GMT+3<br>'
              '<b>To: </b>Ron &lt;ron@example.com&gt;<br></div><br>'
              '<div>Note: these are final.</div><div>Here are the numbers.'
              '</div></blockquote></div>',
        ),
        [
          'Fwd: Numbers\n\nFYI\n\nForwarded message, from Dana Levi:\n'
              'Note: these are final.\nHere are the numbers.',
        ],
      );
    });

    test('from Outlook for Windows, in HTML and in any language: from '
        'under the headers, and not the mail under that', () {
      String block(String from, String sent, String who) =>
          '<div><div style="border:none;border-top:solid #E1E1E1 1.0pt;'
          'padding:3.0pt 0in 0in 0in"><p class="MsoNormal"><b>$from:</b> '
          '$who<br><b>$sent:</b> Thursday, October 22, 2026 10:00 AM<br>'
          '<b>To:</b> Ron<br><b>Subject:</b> Numbers<o:p></o:p></p></div>'
          '</div>';
      String forward(String from, String sent) =>
          '<html><body><div class="WordSection1">'
          '<p class="MsoNormal">FYI<o:p></o:p></p>'
          '${block(from, sent, 'Dana Levi &lt;dana@example.com&gt;')}'
          '<p class="MsoNormal">Here are the numbers.<o:p></o:p></p>'
          '${block(from, sent, 'Ron')}'
          '<p class="MsoNormal">Can you send the numbers?<o:p></o:p></p>'
          '</div></body></html>';
      const read = 'FW: Numbers\n\nFYI\n\n'
          'Forwarded message, from Dana Levi:\nHere are the numbers.';
      expect(
        wordsForCar(
          subject: 'FW: Numbers',
          text: '',
          html: forward('From', 'Sent'),
        ),
        [read],
      );
      // Swedish headers, which only the rule over them marks.
      expect(
        wordsForCar(
          subject: 'FW: Numbers',
          text: '',
          html: forward('Från', 'Skickat'),
        ),
        ['FW: Numbers\n\nFYI\n\nForwarded message:\nHere are the numbers.'],
      );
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
        [
          'FW: Numbers\n\nForwarded message, from Dana Levi:\n'
              'Here are the numbers.',
        ],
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

  group('an answer with nothing written in it says so', () {
    const said = 'Nothing new is written in this message, only the '
        'earlier ones.';
    const outlook = '<html><body><div class="WordSection1">'
        '<p class="MsoNormal"><o:p>&nbsp;</o:p></p>'
        '<div><div style="border:none;border-top:solid #E1E1E1 1.0pt;'
        'padding:3.0pt 0in 0in 0in"><p class="MsoNormal"><b>From:</b> '
        'Dana Levi &lt;dana@example.com&gt;<br><b>Sent:</b> Thursday, '
        'October 22, 2026 10:00 AM<br><b>To:</b> Ron<br><b>Subject:</b> '
        'Order<o:p></o:p></p></div></div>'
        '<p class="MsoNormal">Can you confirm the order?<o:p></o:p></p>'
        '</div></body></html>';

    test('from Outlook, whatever its subject: the place is marked', () {
      expect(ownWords(text: '', html: outlook).by, HistoryBy.program);
      for (final subject in [
        'RE: Order',
        '[EXTERNAL] RE: Order',
        'תשובה: הזמנה',
        'Order',
      ]) {
        expect(
          wordsForCar(subject: subject, text: '', html: outlook),
          ['$subject\n\n$said'],
          reason: subject,
        );
      }
    });

    test('from an iPhone with only a picture, under a subject with no '
        '"Re:": the quote is a mail program\'s', () {
      const html = '<div dir="ltr"></div><div><br></div>'
          '<div>Sent from my iPhone</div><div dir="ltr"><br>'
          '<blockquote type="cite">On 14 Dec 2026, at 10:03, Dana '
          '&lt;d@x.com&gt; wrote:<br><br></blockquote></div>'
          '<blockquote type="cite"><div dir="ltr">Can you send photos?'
          '</div></blockquote>';
      expect(
        wordsForCar(subject: 'Photos', text: '', html: html),
        ['Photos\n\n$said'],
      );
      // A quote in HTML is a mail program's whatever is written over it.
      const gmail = '<div>On 14 Dec 2026, Dana wrote:</div>'
          '<blockquote class="gmail_quote">Can you send photos?'
          '</blockquote>';
      expect(ownWords(text: '', html: gmail).by, HistoryBy.program);
      expect(
        wordsForCar(subject: 'Photos', text: '', html: gmail),
        ['Photos\n\n$said'],
      );
      // The same as text, the line inside the quote and over it.
      for (final text in [
        'Sent from my iPhone\n\n'
            '> On 14 Dec 2026, at 10:03, Dana <d@x.com> wrote:\n'
            '> \n> Can you send photos?\n',
        'Sent from my iPhone\n\n'
            'On 14 Dec 2026, at 10:03, Dana <d@x.com> wrote:\n\n'
            '> Can you send photos?\n',
        'Sent from my iPhone\n\n'
            'On 14 Dec 2026, at 10:03, Dana <d@x.com> wrote:\n\n'
            'Can you send photos?\n',
        '-----Original Message-----\nFrom: Dana\n\nCan you send photos?\n',
      ]) {
        expect(ownWords(text: text).by, HistoryBy.program, reason: text);
        expect(
          wordsForCar(subject: 'Photos', text: text),
          ['Photos\n\n$said'],
          reason: text,
        );
      }
    });

    test('in plain text with only a block of headers to go by: under a '
        'subject that is an answer\'s, however it is written', () {
      const text = '\n'
          'From: Dana Levi <dana@example.com>\n'
          'Sent: Thursday, October 22, 2026 10:00 AM\n'
          'To: Ron <ron@example.com>\n'
          'Subject: Order\n'
          '\n'
          'Can you confirm the order?\n';
      expect(ownWords(text: text).by, HistoryBy.headers);
      for (final subject in [
        'RE: Order',
        '[EXTERNAL] RE: Order',
        'EXTERNAL: Re: Order',
        '[Sales] [EXT] RE: Order',
        '*EXTERNAL* re: Order',
        'Re[2]: Order',
        'תשובה: הזמנה',
        'Antw: Order',
        'R: Order',
        'RES: Order',
      ]) {
        expect(isReplySubject(subject), isTrue, reason: subject);
        expect(
          wordsForCar(subject: subject, text: text),
          ['$subject\n\n$said'],
          reason: subject,
        );
      }
      for (final subject in [
        'Order',
        '[EXTERNAL] Order',
        'Regarding: Order',
        'Results: Order',
        'Fw: Order',
      ]) {
        expect(isReplySubject(subject), isFalse, reason: subject);
      }
      for (final subject in [
        'FW: Order',
        '[EXTERNAL] FW: Order',
        'External - Fwd: Order',
        'העבר: הזמנה',
        'מועבר: הזמנה',
      ]) {
        expect(isForwardSubject(subject), isTrue, reason: subject);
      }
      for (final subject in ['Order', 'Re: Fwd: Order', '[FW] Order']) {
        expect(isForwardSubject(subject), isFalse, reason: subject);
      }
    });

    test('but lines that only begin with ">" are read, under a subject '
        'that is no answer\'s', () {
      const text = '> First line of what was pasted\n> Second line\n';
      expect(ownWords(text: text).by, HistoryBy.quotes);
      expect(
        wordsForCar(subject: 'Notes', text: text),
        ['Notes\n\nFirst line of what was pasted\nSecond line'],
      );
      expect(
        wordsForCar(subject: 'Re: Notes', text: text),
        ['Re: Notes\n\n$said'],
      );
    });
  });

  group('what only looks like earlier mail is read', () {
    test('a line over a block of headers, as a web form\'s mail has it',
        () {
      const text = 'New enquiry received:\n'
          'From: John\n'
          'Date: 17 Dec\n'
          'Subject: Quote\n'
          'Message: I need 500 units';
      expect(
        wordsForCar(subject: 'Web site enquiry', text: text),
        ['Web site enquiry\n\n$text'],
      );
      // Under an answer's subject the line is the answer and the block
      // the earlier mail, as Outlook writes a reply in plain text.
      expect(
        wordsForCar(subject: 'RE: Quote', text: text),
        ['RE: Quote\n\nNew enquiry received:'],
      );
    });

    test('a fax\'s and a report\'s From and Sent, in the list\'s few '
        'words', () {
      for (final preview in [
        'Fax received From: 03-5551234 Sent: 17/12/2026 10:03 Pages: 2',
        'Report From: the warehouse team. Sent: 40 boxes at 10:30 today',
      ]) {
        expect(
          wordsForCar(subject: 'Today', preview: preview).single,
          startsWith('Today\n\n$preview'),
          reason: preview,
        );
      }
      // Outlook's own, cut off before its subject, still goes: by the
      // name of the day or the month, or by "To:" after it.
      for (final preview in [
        'Done. From: Dana Levi Sent: Thursday, October 22, 2026 10:00 AM',
        'Done. From: Dana Levi Sent: 22 October 2026 10:00',
        'Done. From: Dana Levi Sent: Thu 22/10/2026 10:00',
        'Done. From: Dana Levi Sent: 22/10/2026 10:00 To: Ron',
      ]) {
        expect(
          wordsForCar(subject: 'RE: Numbers', preview: preview),
          ['RE: Numbers\n\nDone.'],
          reason: preview,
        );
      }
    });

    test('a shipment\'s From, To and Date', () {
      const text = 'Your shipment details:\n'
          'From: Shanghai\n'
          'To: Haifa\n'
          'Date: 12 January\n'
          'Please confirm by Friday.';
      expect(ownWords(text: text).text, text);
      expect(ownWords(text: text).history, isFalse);
    });

    test('a meeting moved From one time To another', () {
      const text = 'Meeting moved.\nFrom: 10:00\nTo: 11:00\nSee you.';
      expect(ownWords(text: text).text, text);
    });

    test('a bank\'s notice, its From, To and Date in a table', () {
      const html = '<table><tr><td>From:</td><td>Account 123</td></tr>'
          '<tr><td>To:</td><td>Dana Levi</td></tr>'
          '<tr><td>Date:</td><td>12 January 2026</td></tr></table>'
          '<p>Thank you for banking with us.</p>';
      expect(ownWords(text: '', html: html).history, isFalse);
      expect(
        wordsForCar(subject: 'Transfer made', text: '', html: html),
        [
          'Transfer made\n\nFrom: Account 123\nTo: Dana Levi\n'
              'Date: 12 January 2026\nThank you for banking with us.',
        ],
      );
    });

    test('what a form on a web site sends', () {
      const text = 'From: John Smith <john@example.com>\n'
          'Subject: Quote request\n'
          'Message Body:\n'
          'Please send a quote for 40 units.';
      expect(ownWords(text: text).text, text);
      expect(
        wordsForCar(subject: 'New enquiry', text: text).single,
        endsWith('Please send a quote for 40 units.'),
      );
    });

    test('a memo that begins From, To, Subject, in English and Hebrew', () {
      for (final text in [
        'From: Dana Levi\nTo: All staff\nSubject: Office closed\n\n'
            'The office is closed on Friday.',
        'מאת: דנה לוי\nאל: כל העובדים\nנושא: המשרד סגור\n\n'
            'המשרד סגור ביום שישי.',
      ]) {
        expect(ownWords(text: text).text, text);
      }
    });

    test('a memo with every line a mail program\'s headers have, under a '
        'subject that is no answer\'s', () {
      const english = 'From: Dana Levi\nTo: All staff\n'
          'Date: 12 January 2026\nSubject: Office closed\n\n'
          'The office is closed on Friday.';
      const hebrew = 'מאת: דנה לוי\nאל: כל העובדים\n'
          'תאריך: 12 בינואר 2026\nנושא: המשרד סגור\n\n'
          'המשרד סגור ביום שישי.';
      expect(
        wordsForCar(subject: 'Office closed', text: english),
        ['Office closed\n\n$english'],
      );
      expect(
        wordsForCar(subject: 'המשרד סגור', text: hebrew),
        ['המשרד סגור\n\n$hebrew'],
      );
      // Under an answer's subject the same lines are the earlier mail.
      expect(
        wordsForCar(subject: 'Re: Office closed', text: english),
        [
          'Re: Office closed\n\nNothing new is written in this message, '
              'only the earlier ones.',
        ],
      );
    });

    test('in the list\'s few words too', () {
      const shipment = 'Shipment From: Shanghai port To: Haifa Date: 12 Jan '
          'please confirm';
      expect(
        wordsForCar(subject: 'Shipment', preview: shipment),
        ['Shipment\n\n$shipment…'],
      );
      const customer = 'Hi Ron, On 3 March the customer wrote: we need the '
          'parts by Friday. Can we';
      expect(
        wordsForCar(subject: 'Parts', preview: customer),
        ['Parts\n\n$customer…'],
      );
      const two = 'On Friday we shipped. On Thu, 22 Oct 2026 at 10:00, Dana '
          'Levi <dana@example.com> wrote: > When?';
      expect(
        wordsForCar(subject: 'Re: Parts', preview: two),
        ['Re: Parts\n\nOn Friday we shipped.'],
      );
    });

    test('"On … wrote:" of the sender\'s own, with their words under it',
        () {
      const text = 'Hi Ron,\n'
          'On 3 March the customer wrote:\n'
          '"We need the parts by Friday."\n'
          'Can we make that? Please call me.';
      final own = ownWords(text: text);
      expect(own.text, text);
      expect(own.history, isFalse);
      // The same line over a quote introduces it, and goes with it.
      expect(
        ownWords(
          text: 'Fine.\nOn 3 March the customer wrote:\n> We need the parts.',
        ).text,
        'Fine.',
      );
    });

    test('the sender\'s last line, straight over the line that introduces '
        'the quote', () {
      expect(
        ownWords(
          text: 'Yes, 5 works.\n'
              'Dana Levi <dana@example.com> wrote:\n'
              '> Does 5 work?',
        ).text,
        'Yes, 5 works.',
      );
      expect(
        ownWords(
          text: '',
          html: '<div>Yes, 5 works.</div>'
              '<div>Dana Levi &lt;dana@example.com&gt; wrote:</div>'
              '<blockquote type="cite">Does 5 work?</blockquote>',
        ).text,
        'Yes, 5 works.',
      );
      expect(
        ownWords(
          text: 'רון שלום,\nב-3 במרץ הלקוח כתב:\n> צריך את החלקים עד שישי.',
        ).text,
        'רון שלום,',
      );
      // A line folded where its second half is one by itself is still one
      // line: the first half begins as they do and ends mid-way.
      expect(
        ownWords(
          text: 'Noon.\n'
              '\n'
              'On Thu, 22 Oct 2026 at 10:00, Dana\n'
              'Levi <dana@example.com> wrote:\n'
              '> Lunch on Friday?',
        ).text,
        'Noon.',
      );
    });

    test('a last line that begins as a phone\'s signature does', () {
      expect(
        wordsForCar(subject: 'משלוח', text: 'נשלח מהמחסן הבוקר.'),
        ['משלוח\n\nנשלח מהמחסן הבוקר.'],
      );
      const office = 'The parts are on their way.\n'
          'Sent from my office this morning';
      expect(ownWords(text: office).text, office);
      // What a phone does sign with still goes.
      for (final signed in [
        'Sent from my iPhone',
        'Sent from my Verizon, Samsung Galaxy smartphone',
        'Sent from my T-Mobile 5G Device',
        'נשלח מה-iPhone שלי',
        'נשלח מהאייפון שלי',
        'נשלח מ-Outlook עבור Android',
      ]) {
        expect(ownWords(text: 'On my way.\n\n$signed').text, 'On my way.',
            reason: signed);
      }
    });

    test('lines moved in from the margin, which Gmail writes as a '
        'blockquote', () {
      final own = ownWords(
        text: '',
        html: '<div>The terms:</div>'
            '<blockquote style="margin:0 0 0 40px;border:none;padding:0px">'
            '<div>Net 30 days.</div><div>Delivery to Haifa.</div>'
            '</blockquote><div>Agreed?</div>',
      );
      expect(own.text,
          'The terms:\nNet 30 days.\nDelivery to Haifa.\nAgreed?');
      expect(own.history, isFalse);
    });

    test('but a blockquote said to be a quote, drawn as one, or under the '
        'line that introduces one, is one', () {
      for (final quote in [
        '<blockquote type="cite">Lunch?</blockquote>',
        '<blockquote class="gmail_quote">Lunch?</blockquote>',
        '<blockquote style="margin:0 0 0 .8ex;border-left:1px solid '
            'rgb(204,204,204);padding-left:1ex">Lunch?</blockquote>',
        '<blockquote style="border-left-width:1px;border-left-style:solid">'
            'Lunch?</blockquote>',
      ]) {
        final own = ownWords(text: '', html: '<div>Fine.</div>$quote');
        expect(own.text, 'Fine.', reason: quote);
        expect(own.history, isTrue, reason: quote);
      }
      // Under the line that introduces one, with nothing else to say so,
      // and the sender's words going on after it.
      final under = ownWords(
        text: '',
        html: '<div>Fine.</div><div>On 22 Oct 2026, Dana Levi wrote:</div>'
            '<blockquote>Lunch?</blockquote><div>See you.</div>',
      );
      expect(under.text, 'Fine.\nSee you.');
      expect(under.history, isTrue);
    });

    test('the text part, where the HTML has no words in it', () {
      final own = ownWords(
        text: 'The numbers are in.',
        html: '<html><body><img src="cid:1"><div> </div></body></html>',
      );
      expect(own.text, 'The numbers are in.');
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

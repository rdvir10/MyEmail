import 'package:flutter/foundation.dart' show immutable;
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

/// How [ownWords] knew the earlier mail in a message, surest last.
enum HistoryBy {
  /// It found none.
  nothing,

  /// Lines with a `>` before them and nothing a mail program wrote over
  /// them. Someone's own lines may begin so.
  quotes,

  /// A block of header lines in the text, "From:", "Sent:", "Subject:". A
  /// memo begins with one, and what a form on a web site sends has one.
  headers,

  /// Something only a mail program writes: the place Outlook marks in
  /// HTML, "Original Message", "Forwarded message", a quote in HTML, or
  /// the line over a quote with an address or the time of day in it.
  program,
}

/// What a message says itself, without the earlier mail quoted under it.
@immutable
class OwnWords {
  const OwnWords(
    this.text, {
    this.history = false,
    this.by = HistoryBy.nothing,
    this.forwarded = false,
    this.earlier = '',
    this.whole = '',
  });

  /// The message's own words. Empty where it has none: a message passed on
  /// with nothing written above it, or one that is only a picture.
  final String text;

  /// Whether earlier mail was found in the message, and left out.
  final bool history;

  /// What it was known by: the surest of what was found. Only
  /// [HistoryBy.program] is certain; by the others a message may only look
  /// as if it had earlier mail in it.
  final HistoryBy by;

  /// Whether what was left out was said to be a message passed on, not one
  /// answered. Outlook marks the two alike, so false does not mean it was
  /// not: the subject says so there (see [isForwardSubject]).
  final bool forwarded;

  /// The earlier mail itself, from where everything under it was left out:
  /// the message passed on or answered, as text, its header lines first.
  /// Empty where there was no such place, only quoted lines here and there.
  /// For reading out a message passed on, by [wordsForCar] alone: it is as
  /// [ownWords] reads it, with the marks it reads by still in.
  final String earlier;

  /// Everything the message has, the history too, as text. For a message
  /// that turned out to have no words of its own where none were expected
  /// to be missing: a memo that begins as a reply's history does.
  final String whole;
}

/// The words of a message that are its own: [html] read where there is
/// any, [text] otherwise, and the history under a reply or a forward left
/// out. For reading a message aloud in the car.
///
/// What counts as history:
///
///  * quoted lines, a `>` before each, and in HTML a `<blockquote>` that
///    is a quote and not an indent (see [_isQuote]). The line that
///    introduces them goes too ("On … wrote:", and what Gmail, Apple Mail
///    and Outlook write in Hebrew, German, French, Spanish, Italian and
///    Dutch). Words written between two quotes stay: an answer given point
///    by point is the message.
///  * everything under such a line with no quote after it, where the line
///    is a mail program's, with an address or the time of day in it: the
///    earlier mail unmarked, as HTML read as text leaves it.
///  * everything from Outlook's header block down ("From:" with both a
///    "Sent:" or "Date:" and a "Subject:" in the lines after it; in Hebrew
///    and five other languages too), and in HTML from where Outlook starts
///    the earlier mail, whatever language its headers are in.
///  * everything from "-----Original Message-----" or "---------- Forwarded
///    message ---------" down.
///
/// Losing what the sender wrote is worse than reading some history, so
/// whatever is in doubt is kept: "From:" and "To:" lines with no subject
/// under them are a shipment's or a meeting's, and "On 3 March the customer
/// wrote:" with words under it is the sender's own sentence.
///
/// Known to miss: a reply written in colour between the lines of an
/// Outlook original, which has nothing to tell the two apart; a header
/// block in a language not listed, in a message with no HTML; history
/// under a line that names nobody's address and no time; and a signature
/// or a legal notice, which are the sender's own words and are kept.
OwnWords ownWords({required String text, String? html}) {
  var read = html == null || html.trim().isEmpty || html.length > _mostHtml
      ? null
      : _readHtml(html);
  // HTML with no words in it, a picture or a frame, beside a text part
  // that has them.
  if (read != null && read.replaceAll(_cutMark, '').trim().isEmpty) {
    read = null;
  }
  final lines = (read ?? text)
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll(_unseen, '')
      .split('\n');

  final kept = <String>[];
  var by = HistoryBy.nothing;
  void found(HistoryBy how) {
    if (how.index > by.index) by = how;
  }

  var forwarded = false;
  // Where the earlier mail starts, once everything under is left out.
  var earlierFrom = -1;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trimRight();
    final bare = _bare(line);
    if (bare == _cutMark) {
      found(HistoryBy.program);
      earlierFrom = i + 1;
      break;
    }
    if (_forwardMark.hasMatch(bare)) {
      found(HistoryBy.program);
      forwarded = true;
      earlierFrom = i + 1;
      break;
    }
    if (_originalMark.hasMatch(bare)) {
      found(HistoryBy.program);
      earlierFrom = i + 1;
      break;
    }
    if (_headerBlockAt(lines, i)) {
      found(HistoryBy.headers);
      earlierFrom = i;
      break;
    }
    final last = _attributionAt(lines, i);
    if (last >= 0) {
      var next = last + 1;
      while (next < lines.length && _bare(lines[next]).isEmpty) {
        next++;
      }
      final whole = [
        for (var j = i; j <= last; j++) _bare(lines[j]),
      ].join(' ');
      final aPrograms = _byAMailProgram.hasMatch(whole);
      // Quoted lines follow: they go one by one below, and words written
      // between them stay.
      if (next < lines.length && _isQuoted(lines[next])) {
        found(aPrograms ? HistoryBy.program : HistoryBy.quotes);
        i = last;
        continue;
      }
      // Anything else under such a line is the earlier mail unmarked, as
      // HTML read as text leaves it, but only under a line a mail program
      // wrote. "On 3 March the customer wrote:" is the sender's, and so is
      // what follows it.
      if (aPrograms) {
        found(HistoryBy.program);
        earlierFrom = last + 1;
        break;
      }
    }
    if (_isQuoted(line)) {
      // A quote in HTML is a mail program's, and so is one in text whose
      // own first line is the line such a program writes, as Apple Mail's
      // is. Bare `>` lines may be anyone's.
      final said = _bare(_unquoted(line));
      found(read != null ||
              (_byAMailProgram.hasMatch(said) &&
                  _attribution.any((a) => a.hasMatch(said)))
          ? HistoryBy.program
          : HistoryBy.quotes);
      continue;
    }
    kept.add(line);
  }
  final history = by != HistoryBy.nothing;

  // What a phone signs with, and the rule Outlook draws above the earlier
  // mail: neither is anything the sender said.
  while (kept.isNotEmpty) {
    final last = _bare(kept.last);
    if (last.isEmpty || _rule.hasMatch(last) || _phoneSignature.hasMatch(last)) {
      kept.removeLast();
    } else {
      break;
    }
  }
  return OwnWords(
    _tidy(kept),
    history: history,
    by: by,
    forwarded: forwarded,
    earlier: earlierFrom < 0
        ? ''
        : _tidy([for (final l in lines.skip(earlierFrom)) l.trimRight()]),
    whole: !history
        ? ''
        : _tidy([
            for (final l in lines)
              if (_bare(l) != _cutMark) _unquoted(l.trimRight()),
          ]),
  );
}

String _tidy(List<String> lines) => lines
    .join('\n')
    .replaceAll(RegExp(r'[ \t]+\n'), '\n')
    .replaceAll(RegExp(r'\n{3,}'), '\n\n')
    .trim();

/// [line] without the `>` marks of a quote before it.
String _unquoted(String line) =>
    line.replaceFirst(RegExp(r'^\s*(?:>\s?)+'), '');

/// Whether [subject] says its message was passed on: "Fw:", "Fwd:", and
/// what Outlook and Gmail write in Hebrew, German and French. Past
/// whatever a mail server put before it ([_subjectTags]).
bool isForwardSubject(String subject) =>
    _forwardSubject.hasMatch(subject.replaceFirst(_subjectTags, ''));

final _forwardSubject = RegExp(
  r'^(fw|fwd|wg|tr|הועבר|העברה|העבר|מועבר)\s*:',
  caseSensitive: false,
);

/// Whether [subject] says its message is an answer: "Re:", "Re[2]:", and
/// what Outlook writes in Hebrew, German, Dutch, Italian, Portuguese and
/// Swedish. Past whatever a mail server put before it ([_subjectTags]).
bool isReplySubject(String subject) =>
    _replySubject.hasMatch(subject.replaceFirst(_subjectTags, ''));

final _replySubject = RegExp(
  r'^(re(?:\[\d+\])?|aw|sv|antw|r|res|תגובה|תשובה|השב)\s*:',
  caseSensitive: false,
);

/// What a company's mail server writes before a subject, and a mailing
/// list: "[EXTERNAL]", "[Sales]", "EXTERNAL:", "*EXT*", any number of them.
/// "[EXTERNAL] RE: Order" is an answer all the same.
final _subjectTags = RegExp(
  r'^(?:\s*(?:\[[^\]]{0,40}\]|\*{1,3}[^*]{1,30}\*{1,3}|'
  r'(?:external|extern|ext|caution|warning|spam|חיצוני)\b\s*[:\-–]?))*\s*',
  caseSensitive: false,
);

/// HTML longer than this is not read for its structure: reading it takes
/// longer than a notification should wait. Its text is used as it came.
const _mostHtml = 400000;

/// A line no message has, written by [_readHtml] where Outlook starts the
/// earlier mail.
const _cutMark = '\u0001earlier-mail\u0001';

/// Characters that take no room and say nothing: marks of direction, which
/// Gmail wraps a Hebrew "On … wrote:" line in, zero-width spaces, and the
/// byte-order mark.
final _unseen = RegExp('[\u200B\u200C\u200D\uFEFF]');
final _direction = RegExp('[\u200E\u200F\u202A-\u202E\u2066-\u2069]');

/// [line] as it is matched: without marks of direction, the asterisks a
/// plain-text copy of Outlook's bold headers has, and the room around it.
String _bare(String line) =>
    line.replaceAll(_direction, '').replaceAll('*', '').trim();

bool _isQuoted(String line) => _bare(line).startsWith('>');

final _forwardMark = RegExp(
  r'^(?:[-_=]{2,}\s*(?:forwarded message|הודעה שהועברה|הודעה מועברת|'
  r'weitergeleitete nachricht|message transféré|mensaje reenviado)'
  r'\s*[-_=]{2,}|begin forwarded message:)$',
  caseSensitive: false,
);

final _originalMark = RegExp(
  r'^[-_=]{2,}\s*(?:original message|הודעה מקורית|ursprüngliche nachricht|'
  r"message d'origine|mensaje original)\s*[-_=]{2,}$",
  caseSensitive: false,
);

final _headerFrom = RegExp(r'^(?:From|מאת|Von|De|Da|Van)\s*:\s*\S');
final _headerDate = RegExp(
  r'^(?:Sent|Date|נשלח|תאריך|Gesendet|Datum|Envoyé|Enviado(?: el)?|'
  r'Enviada em|Fecha|Data|Inviato|Verzonden)\s*:',
);
final _headerSubject = RegExp(
  r'^(?:Subject|נושא|Betreff|Objet|Asunto|Assunto|Oggetto|Onderwerp)\s*:',
);

/// Whether a mail program's header block starts at [i]: a "From:" line
/// with both a "Sent:" or "Date:" line and a "Subject:" line among the
/// eight lines that have anything on them after it. Outlook's, Gmail's and
/// Apple Mail's blocks have both. A shipment's "From: Shanghai", "To:
/// Haifa", "Date: 12 January", a meeting moved "From: 10:00", "To: 11:00"
/// and a web form's "From:" and "Subject:" have one or neither, and are
/// what the message says.
bool _headerBlockAt(List<String> lines, int i) {
  if (!_headerFrom.hasMatch(_bare(lines[i]))) return false;
  var seen = 0;
  var date = false;
  var subject = false;
  for (var j = i + 1; j < lines.length && seen < 8; j++) {
    final bare = _bare(lines[j]);
    if (bare.isEmpty) continue;
    seen++;
    if (_headerDate.hasMatch(bare)) date = true;
    if (_headerSubject.hasMatch(bare)) subject = true;
    if (date && subject) return true;
  }
  return false;
}

final _attribution = [
  // Gmail, Apple Mail, Thunderbird and MyEmail itself, in English. A date
  // or an address is asked for in each, so that a sentence of the
  // sender's own ending "wrote:" is not taken for one.
  RegExp(r'^On\s(?=.*[\d@]).{6,}\swrote:$'),
  // No "On": the name, the address, "wrote:".
  RegExp(r'^.{1,120}<[^<>\s]+@[^<>\s]+>\s*wrote:$'),
  // Gmail in Hebrew: "בתאריך יום ה׳, 22 באוק׳ 2026 ב-10:00 מאת Dana <…>:".
  RegExp(r'^בתאריך\s(?=.*\d).{6,}מאת.{1,200}:$'),
  // Apple Mail in Hebrew: "ב-22 באוק׳ 2026, בשעה 10:00, Dana <…> כתב/ה:".
  RegExp(r'^(?=.*\d).{6,}\s(?:כתב|כתבה|כתב/ה)\s*:$'),
  RegExp(r'^Am\s(?=.*\d).{6,}\sschrieb\s.{1,200}:$'),
  RegExp(r'^Le\s(?=.*\d).{6,}\sa écrit\s*:$'),
  RegExp(r'^El\s(?=.*\d).{6,}\sescribió\s*:$'),
  RegExp(r'^Il\s(?=.*\d).{6,}\sha scritto\s*:$'),
  RegExp(r'^Op\s(?=.*\d).{6,}\sschreef\s.{1,200}:$'),
];

/// What only a mail program puts in the line over the earlier mail: the
/// sender's address, or the time of day it was sent.
final _byAMailProgram = RegExp(
  r'[^\s<>@]@[^\s<>@]+\.[^\s<>@]|\b\d{1,2}:\d{2}\b',
);

/// A first line that is the start of such a line folded, and not a
/// sentence of the sender's: it begins as they do, has a number in it and
/// ends in the middle of things.
final _startsFolded = RegExp(
  r'^(?:On|בתאריך|Am|Le|El|Il|Op)\s(?=.*\d).*[^.!?,;:]$',
);

/// Where the line that introduces a quote ends, if one starts at [i]: [i]
/// itself, or a line or two on where a long one was folded, as Gmail folds
/// `On …, Dana Levi <dana@example.com>` and `wrote:` at 78 characters.
/// The folded-off end is a few words at most. -1 where none starts there.
///
/// Not from [i] where the line after it is such a line by itself: then
/// [i] is the sender's last line, "Yes, 5 works.", straight over
/// `Dana Levi <dana@example.com> wrote:`, and it stays.
int _attributionAt(List<String> lines, int i) {
  final first = _bare(lines[i]);
  var joined = first;
  if (joined.isEmpty || joined.startsWith('>')) return -1;
  for (var last = i; last < lines.length && last <= i + 2; last++) {
    if (last > i) {
      final more = _bare(lines[last]);
      if (more.isEmpty || more.startsWith('>')) return -1;
      if (more.split(RegExp(r'\s+')).length > 4) return -1;
      joined = '$joined $more';
    }
    if (joined.length > 400) return -1;
    if (joined.endsWith(':') && _attribution.any((a) => a.hasMatch(joined))) {
      if (last > i && !_startsFolded.hasMatch(first)) {
        for (var from = i + 1; from <= last; from++) {
          final rest = [
            for (var j = from; j <= last; j++) _bare(lines[j]),
          ].join(' ');
          if (_attribution.any((a) => a.hasMatch(rest))) return -1;
        }
      }
      return last;
    }
  }
  return -1;
}

/// A line that is only a rule: Outlook's row of underscores above the
/// earlier mail, or dashes.
final _rule = RegExp(r'^[-_=\s]{3,}$');

/// The line a phone signs with. Its wording names the device or the mail
/// program: "Sent from my office this morning" and "נשלח מהמחסן הבוקר."
/// are messages, a whole one sometimes.
final _phoneSignature = RegExp(
  r'^(?:sent from (?:my (?:[\w,.-]+ ){0,4}?(?:iphone|ipad|galaxy|samsung|'
  r'android|pixel|phone|smartphone|mobile|device|tablet|blackberry|huawei|'
  r'xiaomi|oneplus)\b.{0,12}|outlook.{0,30}|yahoo mail.{0,30}|'
  r'mail for windows.{0,10}|proton ?mail.{0,20})|get outlook for \w+.*|'
  r'נשלח מ(?:\S+\s){0,3}?\S*(?:שלי|iphone|ipad|galaxy|android|outlook|'
  r'אייפון|אייפד|גלקסי|אנדרואיד|סמסונג)\S{0,3}(?: עבור \S+)?)$',
  caseSensitive: false,
);

/// Where Outlook starts the earlier mail in HTML, by the element's id: on
/// the web and the new Outlook, and on its phone apps.
const _earlierMailIds = {
  'divRplyFwdMsg',
  'x_divRplyFwdMsg',
  'appendonsend',
  'x_appendonsend',
  'mail-editor-reference-message-container',
};

/// And by its class: Yahoo's and Proton's.
const _earlierMailClasses = {'yahoo_quoted', 'protonmail_quote'};

/// The classes mail programs give the `<blockquote>` of a quote.
const _quoteClasses = {
  'gmail_quote',
  'protonmail_quote',
  'yahoo_quoted',
  'tutanota_quote',
};

/// The line down the side of a quote, on whichever side the language
/// puts it.
final _sideBorder = RegExp(
  r'border-(?:left|right|inline-start)(?:-style)?\s*:[^;]*'
  r'\b(?:solid|dashed|dotted|double)',
  caseSensitive: false,
);

/// Whether [blockquote] quotes earlier mail: said to be one (`type="cite"`,
/// as Apple Mail and Thunderbird say it), of a class that is, with a line
/// down its side as Gmail and MyEmail draw one, or straight under a line
/// that introduces one ([under]). Any other is the sender's own, moved in
/// from the margin: Gmail's indent button writes a `<blockquote>` with no
/// border, and the terms someone set out that way are the message.
bool _isQuote(dom.Element blockquote, String under) =>
    blockquote.attributes['type']?.toLowerCase() == 'cite' ||
    blockquote.classes.any(_quoteClasses.contains) ||
    _sideBorder.hasMatch(blockquote.attributes['style'] ?? '') ||
    _attribution.any((a) => a.hasMatch(_bare(under)));

/// Outlook for Windows starts the earlier mail with a rule drawn as a
/// border, in one of two blues, over the headers, in whatever language
/// they are.
final _outlookRule = RegExp(
  r'border-top\s*:\s*solid\s+#(?:E1E1E1|B5C4DF)',
  caseSensitive: false,
);

final _hidden = RegExp(r'display\s*:\s*none', caseSensitive: false);

/// [html] as text, a line where the markup breaks one, with a `>` before
/// each line of a quote and [_cutMark] where Outlook starts the earlier
/// mail, so [ownWords] reads it as it reads a plain message. All of it,
/// the earlier mail too: a message passed on is read out from there.
String _readHtml(String html) {
  const blocks = {
    'p', 'div', 'li', 'tr', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'pre',
    'ul', 'ol', 'table', 'hr', 'section', 'article', 'header', 'footer',
  };
  const unread = {'script', 'style', 'head', 'title', 'template', 'noscript'};

  void walk(dom.Node node, _Lines out, {bool pre = false}) {
    if (node is dom.Text) {
      // As a browser shows it: any run of spaces and line ends is a space.
      out.write(pre ? node.text : node.text.replaceAll(RegExp(r'\s+'), ' '));
      return;
    }
    if (node is! dom.Element) {
      for (final child in node.nodes) {
        walk(child, out, pre: pre);
      }
      return;
    }
    final tag = node.localName;
    if (unread.contains(tag)) return;
    final style = node.attributes['style'] ?? '';
    // What a newsletter hides to show in the list's second line.
    if (_hidden.hasMatch(style)) return;
    final marked = _earlierMailIds.contains(node.id) ||
        node.classes.any(_earlierMailClasses.contains) ||
        (_outlookRule.hasMatch(style) &&
            RegExp(r'^\s*\S{1,14}\s*:').hasMatch(node.text));
    if (marked) {
      out.endLine();
      out.write('$_cutMark\n');
    }
    if (tag == 'br') {
      out.write('\n');
      return;
    }
    if (tag == 'blockquote' && _isQuote(node, out.lastLine)) {
      final quoted = _Lines();
      for (final child in node.nodes) {
        walk(child, quoted);
      }
      out.endLine();
      // Its empty lines too: where it is a message passed on, one ends
      // the headers over it.
      for (final l in quoted.toString().trim().split('\n')) {
        final words = l.trim();
        if (words != _cutMark) out.write(words.isEmpty ? '>\n' : '> $words\n');
      }
      return;
    }
    final isBlock = blocks.contains(tag) || tag == 'blockquote';
    if (isBlock) out.endLine();
    for (final child in node.nodes) {
      walk(child, out, pre: pre || tag == 'pre');
    }
    if (isBlock) out.endLine();
    // The headers over the earlier mail are in the element Outlook marks,
    // and the mail itself comes straight after it. An empty line between
    // them, as plain text has one: a message passed on that begins "Order
    // no: 12345" is told from its headers by it.
    if (marked) {
      out.endLine();
      out.write('\n');
    }
    // Cells of a row side by side, not run together.
    if (tag == 'td' || tag == 'th') out.write(' ');
  }

  final out = _Lines();
  walk(html_parser.parse(html), out);
  return out
      .toString()
      .replaceAll('\u00A0', ' ')
      .replaceAll(RegExp(r'[ \t]+'), ' ')
      .replaceAll(RegExp(r' ?\n ?'), '\n');
}

/// Text being written, which knows whether it is at the start of a line:
/// asking a StringBuffer means copying all of it, once for every block of
/// a long newsletter.
class _Lines {
  final _text = StringBuffer();
  bool _atStart = true;
  String _line = '';
  String _last = '';

  /// The last line written that has anything on it, the one being written
  /// if it has.
  String get lastLine => _line.trim().isEmpty ? _last : _line;

  void write(String more) {
    if (more.isEmpty) return;
    _text.write(more);
    _atStart = more.endsWith('\n');
    final lines = more.split('\n');
    for (var i = 0; i < lines.length; i++) {
      if (i > 0) {
        if (_line.trim().isNotEmpty) _last = _line;
        _line = '';
      }
      _line += lines[i];
    }
    // Only its end is ever asked for, and a page with no line ends at all
    // would otherwise be copied once for every piece of it.
    if (_line.length > 1000) _line = _line.substring(_line.length - 500);
  }

  /// A line end, unless one was just written or nothing has been.
  void endLine() {
    if (!_atStart) write('\n');
  }

  @override
  String toString() => _text.toString();
}

/// The most characters in one part of [wordsForCar]. Android cuts each
/// message of a messaging notification off at 1024 (its
/// `MAX_CHARSEQUENCE_LENGTH`, lowered from 5120 so that whole e-mails were
/// not put in one), so a message longer than that goes in parts.
const carPartLength = 1000;

/// The most parts [wordsForCar] makes: about four minutes read aloud. Past
/// it the last part says there is more.
const carParts = 4;

/// What the car reads out for a message: its [subject], then its own words
/// (see [ownWords]) from [text] and [html], its body. Where the body could
/// not be had, both null, [preview], the few words the list shows. In parts
/// of [carPartLength] at most, cut at the end of a paragraph or a sentence
/// where there is one, and never more than [carParts].
///
/// A message passed on is sent to be read: what the sender wrote above it,
/// if anything, then "Forwarded message, from Dana Levi:" and that
/// message's own words, its own history left out as this one's is.
/// However much was written above: a signature and a legal notice are
/// words too, and what was passed on is why it was sent.
///
/// A message with nothing of its own says which: an answer with only the
/// earlier mail in it, or no text at all. That it is only earlier mail is
/// said where a mail program marked it ([HistoryBy.program]) or the
/// subject is an answer's. Otherwise the message may only look so, and is
/// read whole: a memo that begins "From:", "Date:", "Subject:", a web
/// form's "New enquiry received:" over such lines, lines someone began
/// with `>`. Addresses of web pages are read as "link": one spelt out is a
/// minute of noise.
List<String> wordsForCar({
  required String subject,
  String? text,
  String? html,
  String preview = '',
}) {
  final topic = subject.trim().isEmpty ? 'No subject' : subject.trim();
  final String said;
  if (text == null && html == null) {
    // The preview is the start of the message run into one line, so the
    // history under a short reply is in it, with no lines to tell it by.
    final history = _historyInLine(preview);
    final few = _forSpeech(ownWords(
      text: history < 0 ? preview : preview.substring(0, history),
    ).text);
    // Cut off wherever its server cut it, so it ends as unfinished.
    said = few.isEmpty || history >= 0 || RegExp(r'[.!?…:]$').hasMatch(few)
        ? few
        : '$few…';
  } else {
    final own = ownWords(text: text ?? '', html: html);
    final words = _forSpeech(own.text);
    final passedOn = own.forwarded || (own.history && isForwardSubject(topic));
    final forwarded = passedOn ? _passedOn(own.earlier) : null;
    // Whether what looks like earlier mail may be the message itself:
    // nothing a mail program wrote says it is earlier, and the subject is
    // not an answer's.
    final mayBeTheMessage = own.history &&
        own.by != HistoryBy.program &&
        !passedOn &&
        !isReplySubject(topic);
    final whole = mayBeTheMessage ? _forSpeech(own.whole) : '';
    if (forwarded != null && forwarded.words.isNotEmpty) {
      final lead = forwarded.from.isEmpty
          ? 'Forwarded message:'
          : 'Forwarded message, from ${forwarded.from}:';
      said = [
        if (words.isNotEmpty) words,
        '$lead\n${forwarded.words}',
      ].join('\n\n');
    } else if (own.by == HistoryBy.headers && whole.isNotEmpty) {
      // A line or two over a block of headers, or nothing over it, under a
      // subject that is neither an answer's nor a forward's: a memo, or
      // what a form on a web site sends. All of it is the message.
      said = whole;
    } else if (words.isNotEmpty) {
      said = words;
    } else if (passedOn) {
      said = 'A forwarded message, with nothing written above it.';
    } else if (!own.history) {
      said = 'This message has no text.';
    } else {
      said = whole.isNotEmpty
          ? whole
          : 'Nothing new is written in this message, only the earlier ones.';
    }
  }
  return partsForCar(said.isEmpty ? topic : '$topic\n\n$said');
}

/// A header line over a message passed on: a word or two, a colon, and
/// what it says. In any language, since the place was found by a mark.
final _headerLine = RegExp(
  r'^[^\s:>]{1,14}(?:\s[^\s:]{1,14})?\s*:(?:\s|$)',
);

/// The header lines mail programs write over a message passed on, in the
/// languages [_headerBlockAt] knows.
final _knownHeader = RegExp(
  r'^(?:From|Sent|Date|To|Cc|Bcc|Subject|Reply-To|Importance|Attachments|'
  r'מאת|נשלח|תאריך|אל|עותק|נושא|Von|Gesendet|Datum|An|Betreff|De|Envoyé|À|'
  r'Objet|Enviado(?: el)?|Enviada em|Fecha|Para|Asunto|Assunto|Da|Inviato|'
  r'A|Oggetto|Data|Van|Verzonden|Aan|Onderwerp|Kopie)\s*:',
  caseSensitive: false,
);

/// The message passed on in [earlier] (see [OwnWords.earlier]): who it was
/// from, by the "From:" line of the headers over it, and its own words for
/// reading out. The other header lines are not read. A message that was
/// itself only passing one on is followed down, twice at most.
({String from, String words}) _passedOn(String earlier, [int depth = 0]) {
  var lines = earlier.split('\n');
  // Apple Mail passes a message on as a quote.
  if (lines.every((l) => l.trim().isEmpty || _isQuoted(l))) {
    lines = [for (final l in lines) _unquoted(l)];
  }
  var at = 0;
  while (at < lines.length &&
      (_bare(lines[at]).isEmpty ||
          _bare(lines[at]) == _cutMark ||
          _rule.hasMatch(_bare(lines[at])))) {
    at++;
  }
  var from = '';
  var headers = 0;
  var subjectPassed = false;
  while (at < lines.length && headers < 10) {
    final bare = _bare(lines[at]);
    // A long list of names folded onto the next line.
    final folded = headers > 0 &&
        bare.isNotEmpty &&
        lines[at].startsWith(RegExp(r'[ \t]'));
    if (!_headerLine.hasMatch(bare) && !folded) break;
    // HTML read as text has no empty line under Outlook's headers where
    // nothing marked them, so past the subject only a line known to be a
    // header is one: "Order no: 12345" and "Dear Dana:" are the message.
    if (subjectPassed && !folded && !_knownHeader.hasMatch(bare)) break;
    if (_headerSubject.hasMatch(bare)) subjectPassed = true;
    if (from.isEmpty && _headerFrom.hasMatch(bare)) {
      from = bare
          .substring(bare.indexOf(':') + 1)
          .replaceAll(RegExp(r'<[^>]*>|\[mailto:[^\]]*\]|["“”]'), '')
          .trim();
    }
    headers++;
    at++;
  }
  final own = ownWords(text: lines.skip(at).join('\n'));
  var words = _forSpeech(own.text);
  if (words.isEmpty && own.earlier.isNotEmpty && depth < 2) {
    final further = _passedOn(own.earlier, depth + 1);
    if (further.words.isNotEmpty) return further;
  }
  if (words.isEmpty && own.history) words = _forSpeech(own.whole);
  return (from: from, words: words);
}

final _marksInLine = RegExp(
  r'(?:^|\s)[-_]{2,}\s*(?:Original Message|Forwarded [Mm]essage)\s*[-_]{2,}',
);
final _fromInLine = RegExp(r'(?:^|\s)(?:From|מאת):\s');
final _sentInLine = RegExp(
  r'\s(?:Sent|נשלח):\s(?:'
  r'(?=.{0,60}?\b\d{1,2}:\d{2}\b).{0,40}?(?:\b(?:Mon|Tue|Wed|Thu|Fri|Sat|'
  r'Sun|Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\b|יום |'
  r'ינואר|פברואר|מרץ|מרס|אפריל|מאי|יוני|יולי|אוגוסט|ספטמבר|אוקטובר|נובמבר|'
  r'דצמבר)|.{1,120}?\s(?:To|אל):\s)',
);
final _onInLine = RegExp(r'(?:^|\s)On\s');

/// Where the earlier mail starts in a preview, which has no line ends: the
/// commonest three of what [ownWords] finds line by line, each asked for
/// as much as it is there. -1 where none is found, and one cut off before
/// its "wrote:" or its "Subject:" is not found, and is read.
int _historyInLine(String preview) {
  var at = _marksInLine.firstMatch(preview)?.start ?? -1;
  int sooner(int found) => at < 0 || found < at ? found : at;

  // "From:" with both "Sent:" or "Date:" and "Subject:" after it, or,
  // since a preview often ends before the subject, with "Sent:" and a
  // date as Outlook writes one, the day or the month by name and the time
  // of day, or "To:" after it. Without them, "From: Shanghai port To:
  // Haifa Date: 12 Jan" is a shipment, and "From: 03-5551234 Sent:
  // 17/12/2026 10:03 Pages: 2" a fax.
  for (final from in _fromInLine.allMatches(preview)) {
    final after = preview.substring(
      from.end,
      from.end + 400 < preview.length ? from.end + 400 : preview.length,
    );
    final dated = RegExp(r'\s(?:Sent|Date|נשלח|תאריך):\s').hasMatch(after) &&
        RegExp(r'\s(?:Subject|נושא):').hasMatch(after);
    if (dated || _sentInLine.hasMatch(after)) {
      at = sooner(from.start);
      break;
    }
  }

  // "On … wrote:" with an address or the time of day in it, from the last
  // "On" before the "wrote:" that has one.
  for (final wrote in RegExp(r'\swrote:').allMatches(preview)) {
    final first = wrote.start > 200 ? wrote.start - 200 : 0;
    var found = -1;
    for (final on in _onInLine.allMatches(preview, first)) {
      if (on.start >= wrote.start) break;
      final line = preview.substring(on.start, wrote.start);
      if (RegExp(r'\d').hasMatch(line) && _byAMailProgram.hasMatch(line)) {
        found = on.start;
      }
    }
    if (found >= 0) {
      at = sooner(found);
      break;
    }
  }
  return at;
}

/// [words] as they are best heard: an address of a web page as "link", and
/// without the marks Outlook's plain text leaves for a picture or an
/// address.
String _forSpeech(String words) => words
    .replaceAll(RegExp(r'\[cid:[^\]\s]*\]'), '')
    .replaceAll(RegExp(r'<(?:https?://|mailto:)[^>\s]*>'), '')
    .replaceAll(RegExp(r'\b(?:https?://|www\.)\S+'), 'link')
    .replaceAll(RegExp(r'[ \t]{2,}'), ' ')
    .replaceAll(RegExp(r' ?\n ?'), '\n')
    .replaceAll(RegExp(r'\n{3,}'), '\n\n')
    .trim();

const _more = ' … The rest is in MyEmail.';

/// [words] in parts of [carPartLength] at most, cut at the end of a
/// paragraph or a sentence where there is one, and never more than
/// [carParts]: past them the last part says there is more.
List<String> partsForCar(String words) {
  final parts = <String>[];
  var rest = words.trim();
  while (rest.isNotEmpty && parts.length < carParts) {
    if (rest.length <= carPartLength) {
      parts.add(rest);
      rest = '';
      break;
    }
    final cut = _breakBefore(rest, carPartLength);
    parts.add(rest.substring(0, cut).trimRight());
    rest = rest.substring(cut).trimLeft();
  }
  if (rest.isNotEmpty) {
    var last = parts.removeLast();
    final room = carPartLength - _more.length;
    if (last.length > room) {
      last = last.substring(0, _breakBefore(last, room)).trimRight();
    }
    parts.add('$last$_more');
  }
  return parts;
}

/// Where to cut [words] at or before [limit]: after the last paragraph in
/// its second half, or else the last sentence, or else the last word.
int _breakBefore(String words, int limit) {
  final from = limit ~/ 2;
  final paragraph = words.lastIndexOf('\n\n', limit);
  if (paragraph >= from) return paragraph;
  var sentence = -1;
  for (final end in RegExp(r'[.!?…](?=\s)|\n').allMatches(words, from)) {
    if (end.end > limit) break;
    sentence = end.end;
  }
  if (sentence > 0) return sentence;
  final space = words.lastIndexOf(' ', limit);
  if (space >= from) return space;
  // No room between words at all: anywhere, but not inside one character.
  final high = words.codeUnitAt(limit - 1) & 0xFC00;
  return high == 0xD800 ? limit - 1 : limit;
}

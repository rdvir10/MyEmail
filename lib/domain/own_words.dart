import 'package:flutter/foundation.dart' show immutable;
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

/// What a message says itself, without the earlier mail quoted under it.
@immutable
class OwnWords {
  const OwnWords(this.text, {this.history = false, this.forwarded = false});

  /// The message's own words. Empty where it has none: a message passed on
  /// with nothing written above it, or one that is only a picture.
  final String text;

  /// Whether earlier mail was found in the message, and left out.
  final bool history;

  /// Whether what was left out was said to be a message passed on, not one
  /// answered. Outlook marks the two alike, so false does not mean it was
  /// not: the subject says so there (see [isForwardSubject]).
  final bool forwarded;
}

/// The words of a message that are its own: [html] read where there is
/// any, [text] otherwise, and the history under a reply or a forward left
/// out. For reading a message aloud in the car, and for what the phone's
/// AI is given to summarise.
///
/// What counts as history:
///
///  * quoted lines, a `>` before each, and a `<blockquote>` in HTML. The
///    line that introduces them goes too ("On … wrote:", and what Gmail,
///    Apple Mail and Outlook write in Hebrew, German, French, Spanish,
///    Italian and Dutch). Words written between two quotes stay: an answer
///    given point by point is the message.
///  * everything from Outlook's header block down ("From:", then "Sent:",
///    "To:" or "Subject:" within a few lines; in Hebrew and four other
///    languages too), and in HTML from where Outlook starts the earlier
///    mail, whatever language its headers are in.
///  * everything from "-----Original Message-----" or "---------- Forwarded
///    message ---------" down.
///
/// Known to miss: a reply written in colour between the lines of an
/// Outlook original, which has nothing to tell the two apart; a header
/// block in a language not listed, in a message with no HTML; and a
/// signature or a legal notice, which are the sender's own words and are
/// kept.
OwnWords ownWords({required String text, String? html}) {
  final read = html == null || html.trim().isEmpty || html.length > _mostHtml
      ? null
      : _readHtml(html);
  final lines = (read ?? text)
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll(_unseen, '')
      .split('\n');

  final kept = <String>[];
  var history = false;
  var forwarded = false;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trimRight();
    final bare = _bare(line);
    if (bare == _cutMark) {
      history = true;
      break;
    }
    if (_forwardMark.hasMatch(bare)) {
      history = true;
      forwarded = true;
      break;
    }
    if (_originalMark.hasMatch(bare) || _headerBlockAt(lines, i)) {
      history = true;
      break;
    }
    final last = _attributionAt(lines, i);
    if (last >= 0) {
      history = true;
      var next = last + 1;
      while (next < lines.length && _bare(lines[next]).isEmpty) {
        next++;
      }
      // Quoted lines follow: they go one by one below, and words written
      // between them stay. Anything else under such a line is the earlier
      // mail unmarked, as HTML read as text leaves it.
      if (next < lines.length && _isQuoted(lines[next])) {
        i = last;
        continue;
      }
      break;
    }
    if (_isQuoted(line)) {
      history = true;
      continue;
    }
    kept.add(line);
  }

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
  final own = kept
      .join('\n')
      .replaceAll(RegExp(r'[ \t]+\n'), '\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  return OwnWords(own, history: history, forwarded: forwarded);
}

/// Whether [subject] says its message was passed on: "Fw:", "Fwd:", and
/// what Outlook and Gmail write in Hebrew, German and French.
bool isForwardSubject(String subject) => _forwardSubject.hasMatch(subject);

final _forwardSubject = RegExp(
  r'^\s*(fw|fwd|wg|tr|הועבר|העברה)\s*:',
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
final _headerNext = RegExp(
  r'^(?:Sent|Date|To|Subject|נשלח|תאריך|אל|נושא|Gesendet|Datum|An|Betreff|'
  r'Envoyé|À|Objet|Enviado|Fecha|Para|Asunto|Inviato|Oggetto|Verzonden|'
  r'Aan|Onderwerp)\s*:',
);

/// Whether Outlook's header block starts at [i]: a "From:" line with
/// "Sent:", "Date:", "To:" or "Subject:" within the four lines that have
/// anything on them after it. The second line is asked for so that a
/// message which itself says "From: the desk of …" is not cut there.
bool _headerBlockAt(List<String> lines, int i) {
  if (!_headerFrom.hasMatch(_bare(lines[i]))) return false;
  var seen = 0;
  for (var j = i + 1; j < lines.length && seen < 4; j++) {
    final bare = _bare(lines[j]);
    if (bare.isEmpty) continue;
    if (_headerNext.hasMatch(bare)) return true;
    seen++;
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

/// Where the line that introduces a quote ends, if one starts at [i]: [i]
/// itself, or a line or two on where a long one was folded, as Gmail folds
/// `On …, Dana Levi <dana@example.com>` and `wrote:` at 78 characters.
/// The folded-off end is a few words at most. -1 where none starts there.
int _attributionAt(List<String> lines, int i) {
  var joined = _bare(lines[i]);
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
      return last;
    }
  }
  return -1;
}

/// A line that is only a rule: Outlook's row of underscores above the
/// earlier mail, or dashes.
final _rule = RegExp(r'^[-_=\s]{3,}$');

final _phoneSignature = RegExp(
  r'^(?:sent from (?:my \w[\w ]{0,30}|outlook.{0,30}|yahoo mail.{0,30}|'
  r'mail for windows.{0,10}|proton ?mail.{0,20})|get outlook for \w+.*|'
  r'נשלח מה.{1,30})$',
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

/// Outlook for Windows starts the earlier mail with a rule drawn as a
/// border, in one of two blues, over the headers, in whatever language
/// they are.
final _outlookRule = RegExp(
  r'border-top\s*:\s*solid\s+#(?:E1E1E1|B5C4DF)',
  caseSensitive: false,
);

final _hidden = RegExp(r'display\s*:\s*none', caseSensitive: false);

class _EarlierMail implements Exception {
  const _EarlierMail();
}

/// [html] as text, a line where the markup breaks one, with a `>` before
/// each line of a `<blockquote>` and [_cutMark] where Outlook starts the
/// earlier mail, so [ownWords] reads it as it reads a plain message.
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
    if (_earlierMailIds.contains(node.id) ||
        node.classes.any(_earlierMailClasses.contains) ||
        (_outlookRule.hasMatch(style) &&
            RegExp(r'^\s*\S{1,14}\s*:').hasMatch(node.text))) {
      out.endLine();
      out.write('$_cutMark\n');
      throw const _EarlierMail();
    }
    if (tag == 'br') {
      out.write('\n');
      return;
    }
    if (tag == 'blockquote') {
      final quoted = _Lines();
      var ended = false;
      try {
        for (final child in node.nodes) {
          walk(child, quoted);
        }
      } on _EarlierMail {
        ended = true;
      }
      out.endLine();
      for (final l in quoted.toString().split('\n')) {
        if (l.trim().isNotEmpty) out.write('> ${l.trim()}\n');
      }
      if (ended) throw const _EarlierMail();
      return;
    }
    final isBlock = blocks.contains(tag);
    if (isBlock) out.endLine();
    for (final child in node.nodes) {
      walk(child, out, pre: pre || tag == 'pre');
    }
    if (isBlock) out.endLine();
    // Cells of a row side by side, not run together.
    if (tag == 'td' || tag == 'th') out.write(' ');
  }

  final out = _Lines();
  try {
    walk(html_parser.parse(html), out);
  } on _EarlierMail {
    // Nothing under it is read.
  }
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

  void write(String more) {
    if (more.isEmpty) return;
    _text.write(more);
    _atStart = more.endsWith('\n');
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
/// A message with nothing of its own says which: passed on with nothing
/// written above it, only earlier mail, or no text at all. Addresses of web
/// pages are read as "link": one spelt out is a minute of noise.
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
    final history = _historyInLine.firstMatch(preview);
    final few = _forSpeech(ownWords(
      text: history == null ? preview : preview.substring(0, history.start),
    ).text);
    // Cut off wherever its server cut it, so it ends as unfinished.
    said = few.isEmpty || history != null || RegExp(r'[.!?…:]$').hasMatch(few)
        ? few
        : '$few…';
  } else {
    final own = ownWords(text: text ?? '', html: html);
    final words = _forSpeech(own.text);
    said = words.isNotEmpty
        ? words
        : own.forwarded || (own.history && isForwardSubject(topic))
            ? 'A forwarded message, with nothing written above it.'
            : own.history
                ? 'Nothing new is written in this message, only the '
                    'earlier ones.'
                : 'This message has no text.';
  }
  return _inParts(said.isEmpty ? topic : '$topic\n\n$said');
}

/// Where the earlier mail starts in a preview, which has no line ends: the
/// commonest three of what [ownWords] finds line by line. One cut off
/// before its "wrote:" is not found, and is read.
final _historyInLine = RegExp(
  r'(?:^|\s)(?:On\s(?=.{0,160}?\d).{6,160}?\swrote:|'
  r'[-_]{2,}\s*(?:Original Message|Forwarded [Mm]essage)\s*[-_]{2,}|'
  r'(?:From|מאת):\s.{1,160}?\s(?:Sent|Date|נשלח|תאריך):\s)',
);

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

List<String> _inParts(String words) {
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

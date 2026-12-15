import 'package:flutter/foundation.dart' show debugPrint;

/// How long each part of one send took, said in the log twice: as the
/// server accepts the message (or refuses it), and once what follows has
/// been done. So a slow send can be read off the phone afterwards, in
/// Settings, About, Recent log, and the part that was slow seen.
///
/// Counts and milliseconds only: never an address, a subject, or the words
/// of an error, which can carry either. A failure is said by its type.
class SendTiming {
  SendTiming(this.kind, {this.attachments = 0}) : number = ++_sends;

  static int _sends = 0;

  /// Which send this is since the app started, so the two lines of one can
  /// be told apart from another's sent at the same time.
  final int number;

  /// What sort of account, and which way it went: "gmail over SMTP".
  final String kind;

  final int attachments;

  final _clock = Stopwatch()..start();

  /// The steps up to the server's answer, in the order they finished.
  final _before = <String, int>{};

  /// The steps after it.
  final _after = <String, int>{};

  int? _acceptedAt;

  /// The step the token is fetched within, said beside it: the token is
  /// asked for by the sender, as part of what the server takes.
  static const token = 'token';

  /// [work], timed as [step]. A step done more than once (a mark for each
  /// message forwarded, a token for each request) is said once, added up.
  Future<T> time<T>(String step, Future<T> Function() work) async {
    final started = _clock.elapsedMilliseconds;
    try {
      return await work();
    } finally {
      final took = _clock.elapsedMilliseconds - started;
      (_acceptedAt == null ? _before : _after)
          .update(step, (n) => n + took, ifAbsent: () => took);
    }
  }

  /// The server has the message.
  void accepted() {
    final at = _acceptedAt = _clock.elapsedMilliseconds;
    debugPrint('$_head, ${_steps(_before)}accepted after $at ms');
  }

  /// It did not go: why, by type only.
  void failed(Object error) {
    debugPrint('$_head, ${_steps(_before)}failed after '
        '${_clock.elapsedMilliseconds} ms: ${error.runtimeType}');
  }

  /// What follows the send is done too.
  void done() {
    final steps = _steps(_after);
    debugPrint('[myemail] send $number: then '
        '${steps.isEmpty ? 'nothing, ' : steps}'
        'done after ${_clock.elapsedMilliseconds} ms');
  }

  String get _head => '[myemail] send $number: $kind, '
      '$attachments attachment${attachments == 1 ? '' : 's'}';

  /// "credentials 3 ms, server 812 ms (token 2 ms), ", each step that ran.
  static String _steps(Map<String, int> steps) {
    final out = StringBuffer();
    final tokens = steps[token];
    for (final MapEntry(key: step, value: ms) in steps.entries) {
      if (step == token) continue;
      out.write('$step $ms ms');
      if (step == 'server' && tokens != null) out.write(' (token $tokens ms)');
      out.write(', ');
    }
    return out.toString();
  }
}

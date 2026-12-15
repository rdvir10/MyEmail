import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/duet/duet_meetings.dart' show DuetMeetingsStatus;
import '../../data/duet/duet_uploader.dart';
import '../../data/ui_state_store.dart';
import '../../domain/account.dart';
import '../../state/calendar_providers.dart' show deviceCalendarProvider;
import '../../state/calendar_view_providers.dart'
    show calendarAccountsProvider, calendarRefreshProvider;
import '../../state/duet_providers.dart';
import '../../state/meeting_alert_providers.dart' show calendarKeeperProvider;
import '../../state/providers.dart';
import '../messages/date_format.dart';

/// What is wrong with sending to the connector, in a line, for the Claude
/// (Duet) row in Settings, in the words of the Duet screen's own lines.
String duetTroubleLine(DuetTrouble trouble, {required bool use24h}) {
  final since = '${formatDay(trouble.since)}, '
      '${formatClock(trouble.since, use24h: use24h)}';
  return switch (trouble) {
    DuetTrouble(refused: true) => 'The connector refused the upload key',
    DuetTrouble(status: null) => "The connector hasn't answered since $since",
    DuetTrouble(:final status) =>
      'The connector has answered with an error ($status) since $since',
  };
}

/// Settings, Claude (Duet): the Inboxes MyEmail sends to Ron's connector for
/// Claude, where Duet reads them. Text only, the newest messages, after each
/// mail check. And the calendar Duet may add meetings to, which MyEmail
/// takes from the connector at each check (see `takeDuetMeetingsIfDue`).
class DuetScreen extends ConsumerStatefulWidget {
  const DuetScreen({super.key});

  @override
  ConsumerState<DuetScreen> createState() => _DuetScreenState();
}

class _DuetScreenState extends ConsumerState<DuetScreen>
    with WidgetsBindingObserver {
  late final TextEditingController _server = TextEditingController(
    text: ref.read(duetSettingsProvider).server,
  );
  final _key = TextEditingController();
  bool _showKey = false;
  bool _sending = false;

  /// The upload key as it is kept, once read ([_keyLoaded]): null for
  /// none. The field is kept only where it says something else, and never
  /// when emptied: Remove key is for that.
  String? _storedKey;
  bool _keyLoaded = false;

  /// What went wrong with the phone's secure storage, the last time the
  /// key was read, kept or removed here: under the key field until it
  /// works.
  String? _keyProblem;

  /// Taken at the start: the field is kept as the screen closes, when the
  /// providers can no longer be read.
  late final DuetUploader _uploader;

  /// Back taken, the key typed being kept first: see [build].
  bool _leaving = false;

  /// The last pass's line, and when.
  ({String line, DateTime? at, bool ok})? _status;

  /// How the last ask for Duet's meetings went, by the app or the worker.
  DuetMeetingsStatus? _meetings;

  /// What is wrong with sending to the connector, while it lasts: see
  /// [DuetUploader.trouble]. Read as the screen opens, and after what is
  /// done on it.
  DuetTrouble? _trouble;

  /// The accounts on the record of what is on the connector: one no longer
  /// sent is a clear still waiting. Read with [_trouble].
  Set<String> _onRecord = const {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _status = _readStatus();
    // The worker's last pass too, which this copy of the settings did not
    // see: it writes through its own.
    ref
        .read(uiStateStoreProvider)
        .readFresh(UiStateKeys.duetStatus)
        .then((text) {
      if (mounted && !_sending) setState(() => _status = _statusFrom(text));
    });
    ref
        .read(uiStateStoreProvider)
        .readFresh(UiStateKeys.duetMeetingsStatus)
        .then((text) {
      if (mounted) setState(() => _meetings = DuetMeetingsStatus.from(text));
    });
    _uploader = ref.read(duetUploaderProvider);
    _readTrouble();
    var unread = false;
    ref
        .read(credentialStoreProvider)
        .readSecret(DuetUploader.keyName)
        .then<String?>((key) => key, onError: (Object e) {
      debugPrint('[myemail] duet: key not read: ${e.runtimeType}');
      unread = true;
      return null;
    }).then((key) {
      if (!mounted) return;
      final kept = key?.trim() ?? '';
      setState(() {
        _keyLoaded = true;
        _storedKey = kept.isEmpty ? null : kept;
        if (_key.text.isEmpty) _key.text = kept;
        if (unread) _keyProblem = DuetUploader.keyNotRead;
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // A key typed and not yet kept, kept as the screen closes.
    unawaited(_saveTyped());
    _server.dispose();
    _key.dispose();
    super.dispose();
  }

  /// A key typed and not yet kept, kept as the app leaves the front: an
  /// app swiped away or stopped there never closes the screen. Not while
  /// it is only inactive, with the notification shade pulled down, a
  /// system dialog open or another app in focus beside it: a key half
  /// typed would be kept, unseen in the hidden field, and refused.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached) {
      return;
    }
    unawaited(_saveTyped().then((_) {
      if (mounted) setState(() {});
    }));
  }

  /// Back with a key typed and not yet kept: kept first, then the screen
  /// closed, so Settings reads what is wrong with sending with it kept.
  /// Kept only as the screen closed, it was kept after Settings had read.
  Future<void> _keepThenLeave() async {
    if (_leaving) return;
    _leaving = true;
    await _saveTyped();
    if (mounted) Navigator.of(context).pop();
  }

  ({String line, DateTime? at, bool ok})? _readStatus() => _statusFrom(
      ref.read(uiStateStoreProvider).readString(UiStateKeys.duetStatus));

  static ({String line, DateTime? at, bool ok})? _statusFrom(String? text) {
    if (text == null) return null;
    try {
      final j = jsonDecode(text) as Map;
      return (
        line: '${j['line'] ?? ''}',
        at: DateTime.tryParse('${j['at'] ?? ''}'),
        ok: j['ok'] == true,
      );
    } on Object {
      return null;
    }
  }

  Future<void> _readTrouble() async {
    final ui = ref.read(uiStateStoreProvider);
    final trouble =
        await DuetUploader.trouble(ui, ref.read(credentialStoreProvider));
    final onRecord = await DuetUploader.accountsOnRecord(ui);
    if (!mounted) return;
    setState(() {
      _trouble = trouble;
      _onRecord = onRecord;
    });
  }

  /// The key in the field kept (see [DuetUploader.keepKey]): on Done, on
  /// Send now, and as the screen closes. Only a key, and one other than
  /// the one kept: an empty field never takes the kept key away, as it
  /// used to with the last keystroke, before a clear still waiting could
  /// use it. Nor anything before the kept key has been read.
  ///
  /// False where the phone's secure storage would not keep it: said under
  /// the field. Never throws: thrown, Send now spun for ever.
  Future<bool> _saveTyped() async {
    if (!_keyLoaded || !_typedOther) return true;
    final typed = _key.text.trim();
    final was = _storedKey;
    _storedKey = typed;
    try {
      await _uploader.keepKey(typed);
    } catch (e) {
      debugPrint('[myemail] duet: key not kept: ${e.runtimeType}');
      if (_storedKey == typed) _storedKey = was;
      _sayKey('The upload key could not be saved.');
      return false;
    }
    _sayKey(null);
    return true;
  }

  /// [problem] said under the key field, or nothing where null.
  void _sayKey(String? problem) {
    if (!mounted || _keyProblem == problem) return;
    setState(() => _keyProblem = problem);
  }

  /// Whether the field holds a key other than the one kept, as the
  /// connector reads keys: the same key with other dashes or capitals is
  /// not another, and would only send everything again for nothing.
  bool get _typedOther {
    final typed = DuetUploader.typedKey(_key.text);
    return typed.isNotEmpty &&
        typed != DuetUploader.typedKey(_storedKey ?? '');
  }

  /// [work], with Send now spinning and the buttons off until it ends,
  /// however it ends: one that threw (the phone's secure storage failing)
  /// left them so until the screen was closed.
  Future<void> _busy(String what, Future<void> Function() work) async {
    setState(() => _sending = true);
    try {
      await work();
    } catch (e) {
      debugPrint('[myemail] duet: $what stopped: ${e.runtimeType}');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// Remove key: the clears waiting done first, while the key still works
  /// (see [DuetUploader.clearWaiting]), then the key taken away. One that
  /// cannot be done keeps the key, and Ron is told why and asked.
  Future<void> _removeKey() => _busy('Remove key', _clearThenRemove);

  Future<void> _clearThenRemove() async {
    final cleared = await _uploader.clearWaiting();
    if (!mounted) return;
    unawaited(_readTrouble());
    // Not spinning behind the question.
    setState(() {
      _sending = false;
      if (cleared.waiting > 0) _status = _readStatus();
    });
    if (cleared.problem case final problem?) {
      final anyway = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Remove the upload key?'),
          content: Text(
            '$problem What was sent is still on your connector, and '
            'clearing it needs the key. Keep the key and try again later, '
            'or remove it anyway.',
          ),
          actions: [
            TextButton(
              key: const ValueKey('duet-remove-keep'),
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Keep the key'),
            ),
            TextButton(
              key: const ValueKey('duet-remove-anyway'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Remove anyway'),
            ),
          ],
        ),
      );
      if (anyway != true || !mounted) return;
    }
    try {
      await _uploader.removeKey();
    } catch (e) {
      debugPrint('[myemail] duet: key not removed: ${e.runtimeType}');
      _sayKey('The upload key could not be removed.');
      return;
    }
    _sayKey(null);
    // Still on the connector: the accounts still sent, switched on.
    final left = await DuetUploader.accountsOnRecord(_uploader.ui);
    if (!mounted) return;
    unawaited(_readTrouble());
    setState(() {
      _storedKey = null;
      _key.clear();
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        persist: false,
        content: Text(switch (cleared) {
          (waiting: _, problem: _?) => 'Upload key removed. What was not '
              'cleared stays on your connector.',
          _ when left.isNotEmpty => 'Upload key removed. What was sent is '
              'still on your connector: to clear it, put the key back and '
              'switch Duet off.',
          (waiting: 0, problem: _) => 'Upload key removed.',
          _ => 'Cleared from your connector, and the upload key removed.',
        }),
      ));
  }

  Future<void> _send({bool again = false}) =>
      _busy('Send now', () => _sendNow(again: again));

  Future<void> _sendNow({required bool again}) async {
    final uploader = _uploader;
    // Duet's meetings too, where a calendar is named: with no Inbox sent,
    // the take is the only request made with the key, so the only way Send
    // now can find a refused key taken again. Taken before the waits.
    final meetings = ref.read(duetSettingsProvider).meetingsAccountId == null
        ? null
        : (
            take: ref.read(duetMeetingsProvider),
            calendar: ref.read(deviceCalendarProvider),
            refresh: ref.read(calendarRefreshProvider.notifier),
            keeper: ref.read(calendarKeeperProvider),
            ui: ref.read(uiStateStoreProvider),
          );
    // A key typed that could not be kept: not sent with the old one.
    if (!await _saveTyped()) return;
    if (again) await uploader.forgetSent();
    final result = await uploader.run(force: true);
    if (meetings != null) {
      // As the app in front takes them (AppShell), but now.
      String? zone;
      try {
        zone = await meetings.calendar.timeZoneId();
      } catch (_) {
        // Then the one kept, as the background has it.
      }
      final took = await meetings.take.run(zone: zone, force: true);
      if (took.made && took.accountId != null) {
        meetings.refresh.now();
        meetings.keeper.meetingMail(took.accountId!);
      }
      String? asked;
      try {
        asked = await meetings.ui.readFresh(UiStateKeys.duetMeetingsStatus);
      } catch (_) {
        asked = meetings.ui.readString(UiStateKeys.duetMeetingsStatus);
      }
      if (mounted) {
        setState(() => _meetings = DuetMeetingsStatus.from(asked));
      }
    }
    if (!mounted) return;
    unawaited(_readTrouble());
    if (result.ran) setState(() => _status = _readStatus());
    if (!result.ran) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(
          persist: false,
          content: Text('Switch it on and put in the upload key first.'),
        ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settings = ref.watch(duetSettingsProvider);
    final notifier = ref.read(duetSettingsProvider.notifier);
    final accounts = ref.watch(accountsProvider).value ?? const <Account>[];
    // Those whose calendar MyEmail writes to itself: signed in with
    // Microsoft or Google, and not a shared mailbox.
    final calendars = ref.watch(calendarAccountsProvider);
    // Only while switched on with a key, kept or typed (kept as the screen
    // closes): the connector is asked with it.
    final typed = _key.text.trim();
    final meetingsWork =
        settings.enabled && (_storedKey != null || typed.isNotEmpty);
    // None, shown as '' (a dropdown's value), where the account named is
    // no longer one of those.
    final meetingsTo = calendars
            .where((a) => a.id == settings.meetingsAccountId)
            .firstOrNull
            ?.id ??
        '';
    final muted = theme.textTheme.bodySmall
        ?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final use24h = MediaQuery.alwaysUse24HourFormatOf(context);
    String at(DateTime t) =>
        '${formatDay(t)}, ${formatClock(t, use24h: use24h)}';
    final status = _status;
    final trouble = _trouble;
    // A clear still waiting: an account on the connector no longer sent.
    final clearWaiting = _onRecord.any(
        (id) => !settings.enabled || !settings.accounts.contains(id));
    // Not before the kept key is in the field: Send now keeps the field
    // first, and one tapped at once used to put nothing in the kept key's
    // place.
    final canSend = _keyLoaded && !_sending;
    // One line of the last ask for meetings, while a calendar is named.
    final asked = _meetings;
    final meetingsLine = settings.meetingsAccountId == null || asked == null
        ? null
        : switch (asked) {
            DuetMeetingsStatus(heard: 'key', at: final t?) => (
                text: 'The connector refused the upload key · ${at(t)}',
                ok: false,
              ),
            DuetMeetingsStatus(heard: 'silent', at: final t?) => (
                text: "The connector didn't answer · ${at(t)}",
                ok: false,
              ),
            DuetMeetingsStatus(heard: 'error', :final status, at: final t?) =>
              (
                text: 'The connector answered with an error '
                    '(${status ?? 'unknown'}) · ${at(t)}',
                ok: false,
              ),
            DuetMeetingsStatus(heard: 'ok', added: final t?) => (
                text: 'Last meeting added · ${at(t)}',
                ok: true,
              ),
            _ => null,
          };
    final page = Scaffold(
      appBar: AppBar(title: const Text('Claude (Duet)'), centerTitle: false),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 24),
        children: [
          SwitchListTile(
            key: const ValueKey('duet-on'),
            title: const Text('Send my Inboxes to my Claude connector'),
            subtitle: const Text('For Duet to read'),
            value: settings.enabled,
            onChanged: notifier.setEnabled,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: TextField(
              key: const ValueKey('duet-server'),
              controller: _server,
              keyboardType: TextInputType.url,
              // Nothing for the keyboard to learn or offer: an address
              // typed once, and nobody else's.
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(labelText: 'Connector address'),
              onChanged: notifier.setServer,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: TextField(
              key: const ValueKey('duet-key'),
              controller: _key,
              obscureText: !_showKey,
              // Shown or hidden, the keyboard never learns the key, nor
              // offers it again: shown, it is ordinary text to it.
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              textCapitalization: TextCapitalization.characters,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                labelText: 'Upload key',
                hintText: 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
                // Emptied, the kept key stays; typed, it is kept later.
                helperText: !_keyLoaded
                    ? null
                    : typed.isEmpty && _storedKey != null
                        ? 'Your saved key stays until you tap Remove key.'
                        : _typedOther
                            ? 'Saved when you tap Done or Send now, or '
                                'leave this screen.'
                            : null,
                helperMaxLines: 2,
                // The phone's secure storage failing, until it works.
                errorText: _keyProblem,
                errorMaxLines: 2,
                suffixIcon: IconButton(
                  tooltip: _showKey ? 'Hide the key' : 'Show the key',
                  icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _showKey = !_showKey),
                ),
              ),
              // Meetings from Duet need a key: its picker follows the
              // field.
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) async {
                await _saveTyped();
                if (!mounted) return;
                unawaited(_readTrouble());
                setState(() {});
              },
            ),
          ),
          if (_storedKey != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton(
                  key: const ValueKey('duet-remove-key'),
                  onPressed: _sending ? null : _removeKey,
                  child: const Text('Remove key'),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
            child: Text(
              'Accounts sent',
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: theme.colorScheme.primary),
            ),
          ),
          for (final a in accounts) ...[
            CheckboxListTile(
              key: ValueKey('duet-account:${a.id}'),
              controlAffinity: ListTileControlAffinity.leading,
              secondary: CircleAvatar(radius: 8, backgroundColor: Color(a.colorValue)),
              title: Text(a.displayName),
              subtitle: Text(a.emailAddress),
              value: settings.accounts.contains(a.id),
              onChanged: (on) =>
                  notifier.setSent(a.id, on ?? false, address: a.emailAddress),
            ),
            if (settings.accounts.contains(a.id))
              SwitchListTile(
                key: ValueKey('duet-once:${a.id}'),
                contentPadding: const EdgeInsets.only(left: 72, right: 16),
                title: const Text('Only the last day, removed once Duet reads it'),
                value: settings.readOnce.contains(a.id),
                onChanged: (once) => notifier.setReadOnce(a.id, once),
              ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.icon(
                  key: const ValueKey('duet-send'),
                  onPressed: canSend ? _send : null,
                  icon: _sending
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cloud_upload_outlined),
                  label: const Text('Send now'),
                ),
                TextButton(
                  key: const ValueKey('duet-again'),
                  onPressed: canSend ? () => _send(again: true) : null,
                  child: const Text('Send everything again'),
                ),
              ],
            ),
          ),
          if (status != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(
                [
                  status.line,
                  if (status.at != null)
                    '${formatDay(status.at!)}, ${formatClock(status.at!, use24h: use24h)}',
                ].join(' · '),
                key: const ValueKey('duet-status'),
                style: status.ok
                    ? muted
                    : TextStyle(color: theme.colorScheme.error),
              ),
            ),
          // While it lasts, what the checks do about it.
          if (_keyLoaded && _storedKey == null && clearWaiting)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(
                'Not yet cleared from your connector. Put the upload key '
                'back to clear it.',
                key: const ValueKey('duet-not-cleared'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ),
          if (trouble != null && (settings.enabled || clearWaiting))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Text(
                trouble.refused
                    ? "Checks don't send with this key, or ask for Duet's "
                        'meetings, until you change it or Send now gets '
                        'through.'
                    : 'Checks try again less often until the connector '
                        'answers, up to once an hour. Send now tries at '
                        'once.',
                key: const ValueKey('duet-trouble'),
                style: muted,
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
            child: Text(
              "After each mail check, the newest messages in each ticked "
              "account's Inbox go to your connector on Vercel, as text, with "
              'no attachments; what leaves the Inbox leaves the connector too. '
              'An account unticked or removed is cleared from the connector '
              'at the next check. Switched off, everything sent is cleared at '
              'the next check, or at once with Send now, and this then says '
              'Cleared from your connector. While the connector refuses the '
              'key, checks leave it alone, and while it fails they try less '
              'often; Send now always tries at once. Clearing needs the '
              'upload key, so Remove key clears what is waiting before it '
              'removes the key. '
              'An account set to the last day only (Hadco) sends that day, '
              'and each message is removed once Duet has read it, or after a '
              'day. Claude reads them only with the connector key, set in '
              "the connector's Request headers.",
              style: muted,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
            child: Text(
              'Meetings from Duet',
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: theme.colorScheme.primary),
            ),
          ),
          ListTile(
            title: const Text('Duet may add meetings to'),
            subtitle: const Text(
              'Only on this calendar, with nobody invited. Each one is added '
              "at the next check, and you're told.",
            ),
            enabled: meetingsWork,
            trailing: DropdownButton<String>(
              key: const ValueKey('duet-meetings-account'),
              value: meetingsTo,
              onChanged: meetingsWork
                  ? (id) => notifier
                      .setMeetingsAccount(id == null || id.isEmpty ? null : id)
                  : null,
              disabledHint: Text(
                calendars
                        .where((a) => a.id == meetingsTo)
                        .firstOrNull
                        ?.displayName ??
                    'None',
              ),
              items: [
                const DropdownMenuItem(value: '', child: Text('None')),
                for (final a in calendars)
                  DropdownMenuItem(
                    key: ValueKey('duet-meetings-account:${a.id}'),
                    value: a.id,
                    child: Text(a.displayName),
                  ),
              ],
            ),
          ),
          if (!meetingsWork)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
              child: Text(
                'Switch it on and put in the upload key first.',
                key: const ValueKey('duet-meetings-off'),
                style: muted,
              ),
            ),
          if (meetingsLine != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Text(
                meetingsLine.text,
                key: const ValueKey('duet-meetings-status'),
                style: meetingsLine.ok
                    ? muted
                    : theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error),
              ),
            ),
        ],
      ),
    );
    return PopScope<Object?>(
      // Back waits only while there is a key to keep.
      canPop: !_keyLoaded || !_typedOther,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _keepThenLeave();
      },
      child: page,
    );
  }
}

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/duet/duet_meetings.dart' show DuetMeetingsStatus;
import '../../data/duet/duet_uploader.dart';
import '../../data/ui_state_store.dart';
import '../../domain/account.dart';
import '../../state/calendar_view_providers.dart' show calendarAccountsProvider;
import '../../state/duet_providers.dart';
import '../../state/providers.dart';
import '../messages/date_format.dart';

/// Settings, Claude (Duet): the Inboxes MyEmail sends to Ron's connector for
/// Claude, where Duet reads them. Text only, the newest messages, after each
/// mail check. And the calendar Duet may add meetings to, which MyEmail
/// takes from the connector at each check (see `takeDuetMeetingsIfDue`).
class DuetScreen extends ConsumerStatefulWidget {
  const DuetScreen({super.key});

  @override
  ConsumerState<DuetScreen> createState() => _DuetScreenState();
}

class _DuetScreenState extends ConsumerState<DuetScreen> {
  late final TextEditingController _server = TextEditingController(
    text: ref.read(duetSettingsProvider).server,
  );
  final _key = TextEditingController();
  bool _showKey = false;
  bool _sending = false;

  /// The last pass's line, and when.
  ({String line, DateTime? at, bool ok})? _status;

  /// How the last ask for Duet's meetings went, by the app or the worker.
  DuetMeetingsStatus? _meetings;

  @override
  void initState() {
    super.initState();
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
    ref
        .read(credentialStoreProvider)
        .readSecret(DuetUploader.keyName)
        .then((key) {
      if (mounted && key != null) setState(() => _key.text = key);
    });
  }

  @override
  void dispose() {
    _server.dispose();
    _key.dispose();
    super.dispose();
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

  Future<void> _saveKey(String key) async {
    final store = ref.read(credentialStoreProvider);
    final trimmed = key.trim();
    if (trimmed.isEmpty) {
      await store.deleteSecret(DuetUploader.keyName);
    } else {
      await store.writeSecret(DuetUploader.keyName, trimmed);
    }
  }

  /// A key typed: kept, and what the connector last took forgotten, so the
  /// next pass sends every account with it, not hours later. The key itself
  /// is kept only with the account secrets.
  Future<void> _keyTyped(String key) async {
    // Meetings from Duet need a key: its picker follows the field.
    setState(() {});
    // Taken before the wait: the screen may be closed by the time the key
    // is kept, and the records must go all the same.
    final uploader = ref.read(duetUploaderProvider);
    await _saveKey(key);
    await uploader.forgetPosted();
  }

  Future<void> _send({bool again = false}) async {
    setState(() => _sending = true);
    final uploader = ref.read(duetUploaderProvider);
    await _saveKey(_key.text);
    if (again) await uploader.forgetSent();
    final result = await uploader.run(force: true);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _status = result.ran ? _readStatus() : _status;
    });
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
    // Only while switched on with a key: the connector is asked with it.
    final meetingsWork = settings.enabled && _key.text.trim().isNotEmpty;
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
    return Scaffold(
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
              autocorrect: false,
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
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.characters,
              decoration: InputDecoration(
                labelText: 'Upload key',
                hintText: 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
                suffixIcon: IconButton(
                  tooltip: _showKey ? 'Hide the key' : 'Show the key',
                  icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => _showKey = !_showKey),
                ),
              ),
              onChanged: _keyTyped,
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
                  onPressed: _sending ? null : _send,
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
                  onPressed: _sending ? null : () => _send(again: true),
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
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
            child: Text(
              "After each mail check, the newest messages in each ticked "
              "account's Inbox go to your connector on Vercel, as text, with "
              'no attachments; what leaves the Inbox leaves the connector too. '
              'An account unticked or removed is cleared from the connector '
              'at the next check. Switched off, everything sent is cleared at '
              'the next check, or at once with Send now, and this then says '
              'Cleared from your connector. Clearing needs the upload key, so '
              'empty it only after that. '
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
  }
}

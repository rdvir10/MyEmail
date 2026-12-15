import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/duet/duet_uploader.dart';
import '../../domain/account.dart';
import '../../domain/sync_prefs.dart';
import '../../state/contact_providers.dart'
    show contactSyncOnProvider, contactSyncStatusProvider;
import '../../state/providers.dart';
import '../../state/sync_providers.dart';
import '../quick_steps/quick_steps_screen.dart';
import '../../state/update_providers.dart';
import 'about_screen.dart';
import 'accounts_screen.dart';
import 'auto_replies_screen.dart';
import 'calendar_settings_screen.dart';
import 'contact_sync_screen.dart';
import 'duet_screen.dart';
import '../../state/duet_providers.dart';
import 'rules_screen.dart';
import 'backup_screen.dart';
import 'notifications_screen.dart';
import 'signatures_screen.dart';
import 'sync_screen.dart';
import 'threat_check_settings_screen.dart';
import 'view_settings_screen.dart';
import '../shell/app_shortcuts.dart';
import 'home_widgets_screen.dart';

/// Everything that used to be loose entries at the bottom of the folder tree,
/// in one place with a subtitle each saying what is currently set.
///
/// The subtitles are the point. A settings list whose rows say only their own
/// name makes you open every one to find the thing you changed last week.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accounts = ref.watch(accountsProvider).value ?? const [];
    final sync = ref.watch(syncSettingsProvider).value;
    final contactSyncOn = ref.watch(contactSyncOnProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('Settings'), centerTitle: false),
      body: ListView(
        children: [
          const _SectionHeading('Mail'),
          _Row(
            icon: Icons.view_quilt_outlined,
            title: 'View',
            subtitle: const ViewSummary().text(ref),
            onTap: () => _open(context, const ViewSettingsScreen()),
          ),
          _Row(
            icon: Icons.sync,
            title: 'Sync',
            subtitle: switch (sync) {
              null => 'Loading',
              final s when s.mode == SyncMode.periodic =>
                'About every ${_minutes(s.intervalMinutes)}',
              final s => s.mode.label,
            },
            onTap: () => _open(context, const SyncScreen()),
          ),
          _Row(
            icon: Icons.notifications_none,
            title: 'Notifications',
            subtitle: switch (sync) {
              null => 'Loading',
              final s when !s.notify => 'Off',
              final s when !s.syncs => 'On, but nothing is syncing',
              final s => switch (_mutedCount(s, accounts)) {
                  0 => 'On',
                  1 => 'On, 1 account muted',
                  final n => 'On, $n accounts muted',
                },
            },
            onTap: () => _open(context, const NotificationsScreen()),
          ),
          _Row(
            icon: Icons.widgets_outlined,
            title: 'Home screen widgets',
            subtitle: 'What each one counts, and what it is called',
            onTap: () => _open(context, const HomeWidgetsScreen()),
          ),
          _Row(
            icon: Icons.bolt_outlined,
            title: 'Quick Steps',
            subtitle: 'One-tap action chains',
            onTap: () => _open(context, const QuickStepsScreen()),
          ),
          _Row(
            icon: Icons.keyboard_outlined,
            title: 'Keyboard shortcuts',
            subtitle: 'For a keyboard attached to the tablet',
            onTap: () => showShortcutsHelp(context),
          ),
          const Divider(height: 1),
          const _SectionHeading('Accounts'),
          _Row(
            icon: Icons.alternate_email,
            title: 'Accounts',
            subtitle: switch (accounts.length) {
              0 => 'None yet',
              1 => accounts.single.emailAddress,
              final n => '$n accounts',
            },
            onTap: () => _open(context, const AccountsScreen()),
          ),
          _Row(
            icon: Icons.contacts_outlined,
            title: 'Contact sync',
            subtitle: contactSyncSubtitle(
              on: contactSyncOn,
              status: contactSyncOn
                  ? ref.watch(contactSyncStatusProvider)
                  : null,
              accounts: accounts,
              now: DateTime.now(),
              use24h: MediaQuery.alwaysUse24HourFormatOf(context),
            ),
            onTap: () => _open(context, const ContactSyncScreen()),
          ),
          _Row(
            icon: Icons.draw_outlined,
            title: 'Signatures',
            subtitle: 'What is added to the end of a message',
            onTap: () => _open(context, const SignaturesScreen()),
          ),
          _Row(
            icon: Icons.reply_all_outlined,
            title: 'Automatic replies',
            subtitle: 'Out of office, sent by the server',
            onTap: () => _open(context, const AutoRepliesScreen()),
          ),
          _Row(
            icon: Icons.rule_outlined,
            title: 'Rules',
            subtitle: 'What the server does with mail as it arrives',
            onTap: () => _open(context, const RulesScreen()),
          ),
          _Row(
            icon: Icons.calendar_month_outlined,
            title: 'Calendar',
            subtitle: "Microsoft calendars in the phone's calendar",
            onTap: () => _open(context, const CalendarSettingsScreen()),
          ),
          const _DuetRow(),
          _Row(
            icon: Icons.security,
            title: 'Threat check',
            subtitle: 'Google Safe Browsing and VirusTotal keys',
            onTap: () => _open(context, const ThreatCheckSettingsScreen()),
          ),
          const Divider(height: 1),
          const _SectionHeading('This app'),
          _Row(
            icon: Icons.save_alt,
            title: 'Backup',
            subtitle: 'Save your settings to a file, or restore them',
            onTap: () => _open(context, const BackupScreen()),
          ),
          _Row(
            icon: Icons.info_outline,
            title: 'About',
            subtitle: switch (ref.watch(installedVersionValueProvider).value) {
              null => 'Version and updates',
              final v => 'Version ${v.version}, build ${v.build}',
            },
            onTap: () => _open(context, const AboutScreen()),
          ),
        ],
      ),
    );
  }

  /// Muted accounts that are still here. A mute outlives the account it
  /// was for, so counting every id kept saying "1 account muted" after that
  /// account was removed.
  static int _mutedCount(SyncPrefs sync, List<Account> accounts) =>
      accounts.where((a) => sync.mutedAccountIds.contains(a.id)).length;

  static String _minutes(int minutes) => switch (minutes) {
        < 60 => '$minutes minutes',
        60 => 'hour',
        _ => '${minutes ~/ 60} hours',
      };

  static void _open(BuildContext context, Widget screen) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => screen),
      );
}

/// The Claude (Duet) row: what is sent to the connector, or, while it
/// lasts, what is wrong with sending it (see `DuetUploader.trouble`): a
/// routine pass otherwise sends nothing, quietly. Switched off, or with no
/// Inbox ticked, a clear still waiting after a try that failed is said
/// too: what was sent stays on the connector meanwhile. That is read as
/// Settings opens, since the worker writes it too, and again on coming back
/// from the Duet screen, where a key may have changed or Send now got
/// through.
class _DuetRow extends ConsumerStatefulWidget {
  const _DuetRow();

  @override
  ConsumerState<_DuetRow> createState() => _DuetRowState();
}

class _DuetRowState extends ConsumerState<_DuetRow> {
  DuetTrouble? _trouble;

  /// The accounts on the record of what is on the connector.
  Set<String> _onRecord = const {};

  /// Whether an upload key is kept; true where it cannot be read.
  bool _hasKey = true;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    final ui = ref.read(uiStateStoreProvider);
    final secrets = ref.read(credentialStoreProvider);
    final trouble = await DuetUploader.trouble(ui, secrets);
    final onRecord = await DuetUploader.accountsOnRecord(ui);
    var hasKey = true;
    try {
      hasKey = (await secrets.readSecret(DuetUploader.keyName))
              ?.trim()
              .isNotEmpty ??
          false;
    } catch (e) {
      debugPrint('[myemail] duet: key not read: ${e.runtimeType}');
    }
    if (!mounted) return;
    setState(() {
      _trouble = trouble;
      _onRecord = onRecord;
      _hasKey = hasKey;
    });
  }

  @override
  Widget build(BuildContext context) {
    final duet = ref.watch(duetSettingsProvider);
    final trouble = switch (_trouble) {
      final t? when duet.enabled &&
              (duet.accounts.isNotEmpty ||
                  (t.refused && duet.meetingsAccountId != null)) =>
        duetTroubleLine(
          t,
          use24h: MediaQuery.alwaysUse24HourFormatOf(context),
        ),
      _ => null,
    };
    final meetings = duet.meetingsAccountId == null
        ? ''
        : ', and meetings from Duet';
    // A clear still waiting that cannot be done for now: on the record, no
    // longer sent, and its last try failed (the connector refusing or
    // failing), or no key to try with.
    final notCleared = (_trouble != null || !_hasKey) &&
        _onRecord.any((id) => !duet.enabled || !duet.accounts.contains(id));
    const notYet = '. Not yet cleared from your connector';
    return _Row(
      icon: Icons.auto_awesome_outlined,
      title: 'Claude (Duet)',
      subtitle: switch (duet) {
        final d when !d.enabled => notCleared ? 'Off$notYet' : 'Off',
        _ when trouble != null => trouble,
        // Meetings from Duet are on with no Inbox sent.
        final d when d.accounts.isEmpty =>
          '${d.meetingsAccountId == null ? 'Off' : 'Meetings from Duet'}'
              '${notCleared ? notYet : ''}',
        final d when d.accounts.length == 1 =>
          'One Inbox sent to your connector$meetings',
        final d => '${d.accounts.length} Inboxes sent to your connector'
            '$meetings',
      },
      onTap: () async {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const DuetScreen()),
        );
        if (mounted) await _read();
      },
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 6),
      child: Text(
        text,
        style: theme.textTheme.labelMedium
            ?.copyWith(color: theme.colorScheme.primary),
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: false,
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.chevron_right, size: 20),
      onTap: onTap,
    );
  }
}

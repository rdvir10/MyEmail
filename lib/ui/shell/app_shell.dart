import '../../data/duet/duet_meetings.dart';
import '../../data/duet/duet_uploader.dart';
import '../../data/calendar/phone_calendar_sync.dart';
import '../../state/calendar_providers.dart'
    show askedAnswerProvider, deviceCalendarProvider;
import '../../state/calendar_view_providers.dart'
    show
        calendarAccountsProvider,
        calendarPrefsProvider,
        calendarReadAgainProvider,
        calendarRefreshProvider,
        hiddenCalendarsProvider,
        phoneCalendarProvider;
import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/imap/imap_mapping.dart';
import '../../data/mail_engine.dart'
    show
        ContactSyncNotice,
        ContactSyncStatus,
        HearsChangesElsewhere,
        SaysMeetingMailArrived;
import '../../state/contact_providers.dart'
    show contactSyncOnProvider, contactSyncStatusProvider;
import '../settings/contact_sync_screen.dart'
    show ContactSyncScreen, contactSyncAccountName, contactSyncNoticeText;
import '../../domain/mail_message.dart';
import '../../domain/meeting_alerts.dart' show MeetingRef, calendarDayOf;
import '../../data/auth/microsoft_oauth.dart' show SignInExpired;
import '../../domain/account.dart';
import '../../domain/error_report.dart' show ReadableError;
import '../../domain/password_expiry.dart' show passwordAccountOf;
import '../../state/password_providers.dart';
import '../settings/edit_account_screen.dart';
import '../../data/notifications/notification_action_isolate.dart';
import '../../data/notifications/notification_actions.dart';
import '../../data/sync/pass_signal.dart';
import '../../state/compose_providers.dart' show signaturesProvider;
import '../../state/follow_ups.dart';
import '../common/bottom_message.dart';
import '../../data/sync/background_worker.dart'
    show runPendingNotificationActions;
import '../../state/list_filter.dart';
import '../../state/message_providers.dart';
import '../../state/message_transfer.dart';
import '../../state/sync_providers.dart';
import '../../domain/display_settings.dart';
import '../../state/display_providers.dart';
import '../../state/meeting_alert_providers.dart';
import '../../state/meeting_providers.dart';
import '../../state/pane_widths.dart';
import '../../state/providers.dart';
import '../../state/put_away_providers.dart';
import '../../state/search_providers.dart';
import '../../state/waiting_changes.dart';
import '../../domain/draft.dart';
import '../accounts/add_account_screen.dart';
import '../compose/open_compose.dart';
import '../meetings/new_meeting_screen.dart';
import '../calendar/calendar_screen.dart' show CalendarScreen, openMeeting;
import '../calendar/my_day_pane.dart';
import '../calendar/next_meeting_bar.dart' show joinMeeting;
import '../folder_tree/folder_tree_panel.dart';
import '../messages/filter_bar.dart' show ListFilterChoices;
import '../messages/list_columns.dart' show SortButton;
import '../messages/message_list_pane.dart';
import '../messages/reading_pane.dart';
import '../messages/view_options_sheet.dart';
import 'app_shortcuts.dart';
import 'folder_bar_layout.dart';
import 'folder_heading.dart';
import 'mail_calendar_button.dart';
import 'pane_focus.dart';
import 'put_away.dart';
import 'ribbon.dart';

/// Three shapes, chosen on width alone so rotating a tablet moves between
/// them without any state being rebuilt:
///
///  * phone (< 600): folder tree in a slide-out drawer, message list as the
///    body, a message opens as its own screen;
///  * medium (600–1199): tree pane and message list side by side, a message
///    still opens as its own screen;
///  * wide (>= 1200, a tablet in landscape): tree, list and reading pane.
///
/// 600dp is Material's own threshold for a list-detail layout, and the
/// reason it is not higher: a Pixel Tablet in portrait is 800dp wide, so an
/// 840dp breakpoint handed an 11-inch tablet the phone's modal drawer.
///
/// There is deliberately no logic here about which folder to show first: that
/// is derived in [effectiveSelectedFolderIdProvider], so nothing has to be
/// listening at the right moment for the default to take.
class AppShell extends ConsumerStatefulWidget {
  /// How often the lists and the tree on screen ask the server again while
  /// the app is in front; see [listRefreshProvider]. Every account's
  /// Inbox is also checked by the background sync, whose passes say so as
  /// they finish, and the count starts again from each of those; this is
  /// for everything else, and for when that sync is off or Android has
  /// stopped it. A minute, as push checks Microsoft (`pushPollInterval`).
  static const askEvery = Duration(minutes: 1);

  /// Whether a message opens beside or under the list rather than on its own
  /// screen.
  ///
  /// On the shell rather than inside it, because the message list asks the
  /// same question: landing on a message makes sense where there is a pane to
  /// show it in, and means walking into a folder and finding a message open
  /// on top of it where there is not.
  static bool hasReadingPane(double width, ReadingPanePosition position) =>
      switch (position) {
        ReadingPanePosition.off => false,
        ReadingPanePosition.bottom => width >= AppShell.mediumBreakpoint,
        ReadingPanePosition.right => width >= AppShell.wideBreakpoint,
      };

  /// Whether the [Ribbon] is across the top: a wide screen's, wherever the
  /// pane is. The folder tree asks too, and leaves out the Calendar and
  /// Settings it carries.
  static bool hasRibbon(double width) => width >= AppShell.wideBreakpoint;

  const AppShell({super.key});

  static const double mediumBreakpoint = 600;
  static const double wideBreakpoint = 1200;
  static const double treePaneWidth = 300;
  static const double listPaneWidth = 380;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with WidgetsBindingObserver {
  /// The message a notification tap asked for, still waiting for its folder
  /// to load. Cleared as soon as it has been shown.
  String? _pendingMessageId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // After the first frame: the notifier may have to talk to the platform,
    // and selecting a folder during a build is a provider modification while
    // the tree is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _openLaunchMessage();
      _askToRunInBackgroundOnce();
      // A cold start is not a resume, so presses waiting from before the
      // app opened were left until it next came back to the front.
      _carryOutPressedButtons();
      // Meetings made ahead of Send by a screen the app was closed on.
      unawaited(ref
          .read(preparedMeetingLedgerProvider)
          .dropLeftovers(ref.read(mailEngineProvider)));
      unawaited(ref.read(calendarKeeperProvider).keepUp());
      unawaited(ref.read(passwordKeeperProvider).keepUp());
      _contactSyncOpened();
    });
    // Contact sync stopped, or held something back to ask first: said once
    // per stop, as it happens while the app is in front, or when it next
    // comes back (see _contactSyncOpened). Its status is read only while
    // contact sync is switched on for this device: off, nothing runs, and
    // nothing is said.
    ref.listenManual(contactSyncOnProvider, (_, on) {
      _contactSyncStatus?.close();
      _contactSyncStatus = !on
          ? null
          : ref.listenManual(contactSyncStatusProvider, (_, next) {
              if (next.value?.notice case final notice? when !_away) {
                _sayContactSyncNotice(notice, next.value!);
              }
            });
    }, fireImmediately: true);
    // A password's days changed on an account's settings: its reminders
    // move with them.
    void passwordsMoved() => unawaited(
        ref.read(passwordKeeperProvider).keepUp(force: true, reread: false));
    ref.listenManual(passwordDaysProvider, (_, _) => passwordsMoved());
    ref.listenManual(passwordChangedProvider, (_, _) => passwordsMoved());
    // An account signed out because its password was changed: the new
    // password's day, for counting to the next.
    ref.listenManual(folderLoadErrorsProvider, (_, next) {
      for (final problem in next.values) {
        if (problem.error case SignInExpired(:final passwordChangedAt?)
            when hasOwnMicrosoftPassword(problem.account)) {
          ref
              .read(passwordChangedProvider.notifier)
              .signedOutAt(problem.account.id, passwordChangedAt);
        }
      }
    });
    // A calendar changed here, or what is said about meetings: the
    // reminders, the agenda and the widget at once.
    void keepUpNow() => unawaited(ref.read(calendarKeeperProvider).keepUp(
          now: true,
        ));
    ref.listenManual(calendarRefreshProvider, (_, _) => keepUpNow());
    ref.listenManual(calendarPrefsProvider, (_, _) => keepUpNow());
    ref.listenManual(hiddenCalendarsProvider, (_, _) => keepUpNow());
    ref.listenManual(workWeekProvider, (_, _) => keepUpNow());
    // Meeting mail the app's own sync found arriving: that account's
    // calendar read again (calendar idea #74). The background pass sees to
    // what it finds itself.
    if (ref.read(mailEngineProvider) case final SaysMeetingMailArrived says) {
      _meetingMail = says.meetingMailArrived.listen((accountId) {
        if (mounted) ref.read(calendarKeeperProvider).meetingMail(accountId);
      });
    }
    _listenForPressesDone();
    _listenForPassesDone();
    _listenForCalendarsReadAgain();
    // A change kept for later and given up on, by the app or the
    // background: said, once. After the moment it arrives in, since saying
    // it takes it.
    ref.listenManual(failedChangesProvider, (_, next) {
      if (next.isNotEmpty) scheduleMicrotask(_sayGivenUp);
    });
    _keepAsking();
    _putAways = ref.read(appPutAwayProvider).listen((_) => _backToTheMail());
  }

  StreamSubscription<void>? _putAways;
  ProviderSubscription<AsyncValue<ContactSyncStatus>>? _contactSyncStatus;
  StreamSubscription<String>? _meetingMail;

  /// Put away by the person (Home, another app): whatever was open over
  /// the mail closes, a message being written going to Drafts first, and
  /// the list goes back to the Inbox at its newest. The app then reopens on
  /// the mail; a tapped widget or notification takes it on from there.
  Future<void> _backToTheMail() async {
    // Contact sync's run finishes the write in hand and stops: Android may
    // end the app at any moment now, and the next opening carries on.
    unawaited(_stopContactSync());
    await closeForPutAway(
      Navigator.of(context),
      ref.read(putAwayGuardsProvider),
    );
    // Back while that went on, and looking at the list again: moved now, it
    // would jump to the Inbox's top under the person reading it.
    if (!mounted || isInFront()) return;
    ref.read(searchOpenProvider.notifier).close();
    ref.read(folderSearchQueryProvider.notifier).clear();
    ref.read(selectedMessageIdsProvider.notifier).clear();
    ref.read(expandedConversationsProvider.notifier).collapseAll();
    ref.read(collapsedDateGroupsProvider.notifier).openAll();
    ref.read(listFiltersProvider.notifier).clearAll();
    final inbox = inboxToComeBackTo(
      ref.read(effectiveSelectedFolderIdProvider),
      ref.read(folderIndexProvider),
    );
    if (inbox != null) ref.read(selectedFolderIdProvider.notifier).select(inbox);
    ref.read(listToTopProvider.notifier).request();
  }

  Future<void> _stopContactSync() async {
    try {
      await ref.read(mailEngineProvider).contactSync.stop();
    } catch (e) {
      debugPrint('[myemail] contact sync not stopped: ${e.runtimeType}');
    }
  }

  /// MyEmail opened, or back in front after being away: with contact sync
  /// switched on for this device, a run if one is due (the runner says:
  /// the last over an hour ago, or the first sync unfinished, and none
  /// failed in the last five minutes), and the message about the last
  /// stop if it has not been said. Nothing while it is off. Never throws.
  void _contactSyncOpened() {
    if (!mounted || !ref.read(contactSyncOnProvider)) return;
    final sync = ref.read(mailEngineProvider).contactSync;
    unawaited(sync.startIfDue().catchError((Object e) {
      debugPrint('[myemail] contact sync not started: ${e.runtimeType}');
      return false;
    }));
    final status = _contactSyncStatus?.read().value;
    if (status?.notice case final notice?) {
      _sayContactSyncNotice(notice, status!);
    }
  }

  /// The notice last said, so the same stop is not said twice while the
  /// runner is still being told it was seen.
  DateTime? _contactNoticeSaid;

  /// "Contact sync has stopped: 12 deletions need your OK", with Open, and
  /// never a notification. Once per stop: the runner is told it was seen
  /// once it has been, or once the Contact sync screen, which shows it
  /// already, is in front ([ContactSyncScreen.isOpen]: not while Duplicates
  /// to merge or another screen of its own is over it, which shows none).
  void _sayContactSyncNotice(ContactSyncNotice notice, ContactSyncStatus s) {
    if (!mounted || !ref.read(contactSyncOnProvider)) return;
    if (notice.at == _contactNoticeSaid) return;
    _contactNoticeSaid = notice.at;
    final sync = ref.read(mailEngineProvider).contactSync;
    void seen() => unawaited(sync.noticeSeen(notice.at).catchError((Object e) {
          debugPrint('[myemail] contact sync notice kept: ${e.runtimeType}');
        }));
    final accounts = ref.read(accountsProvider).value ?? const <Account>[];
    final graph = accounts.where((a) => a.id == s.graphAccountId).firstOrNull;
    final text = contactSyncNoticeText(
      notice,
      graphName: contactSyncAccountName(graph),
    );
    if (text == null || ContactSyncScreen.isOpen) {
      seen();
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    // Queued behind whatever is along the bottom now, never in its place:
    // that may be a send's or a delete's Undo, and taking it away would
    // take the Undo with it. Seen only when its turn comes: behind a bar
    // that waits to be answered (a held send's), it may not come before
    // the app is ended, and then it is said at the next opening.
    // Each Scaffold showing the bar builds it (one under a pushed screen as
    // well): once is enough.
    var shown = false;
    messenger.showSnackBar(SnackBar(
      key: const ValueKey('contact-sync-notice'),
      duration: const Duration(seconds: 10),
      persist: false,
      content: _WhenShown(
        onShown: () {
          if (shown) return;
          shown = true;
          // The Contact sync screen came in front meanwhile, and shows it.
          if (ContactSyncScreen.isOpen) messenger.removeCurrentSnackBar();
          seen();
        },
        child: Text(text),
      ),
      action: SnackBarAction(
        label: 'Open',
        onPressed: () {
          if (!mounted) return;
          // Said over a screen of its own (Duplicates to merge, say): back
          // to the Contact sync screen under it, never a second one. Said
          // over any other (a reply being written, say), one goes on top,
          // and nothing under it is closed.
          if (ContactSyncScreen.showOpen()) return;
          unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => const ContactSyncScreen(),
          )));
        },
      ),
    ));
  }

  /// See [SyncSettings.askToRunInBackgroundOnce].
  Future<void> _askToRunInBackgroundOnce() async {
    try {
      await ref.read(syncSettingsProvider.notifier).askToRunInBackgroundOnce();
    } catch (e) {
      debugPrint('[myemail] could not ask to run in the background: $e');
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _putAways?.cancel();
    _meetingMail?.cancel();
    // Only if it is still ours: a later window may have taken the name.
    if (IsolateNameServer.lookupPortByName(actionsDonePortName) ==
        _pressesDone.sendPort) {
      IsolateNameServer.removePortNameMapping(actionsDonePortName);
    }
    _pressesDone.close();
    if (IsolateNameServer.lookupPortByName(backgroundPassDonePortName) ==
        _passesDone.sendPort) {
      IsolateNameServer.removePortNameMapping(backgroundPassDonePortName);
    }
    _passesDone.close();
    if (IsolateNameServer.lookupPortByName(calendarReadAgainPortName) ==
        _calendarsReadAgain.sendPort) {
      IsolateNameServer.removePortNameMapping(calendarReadAgainPortName);
    }
    _calendarsReadAgain.close();
    _calendarReadsShown.dispose();
    _asking?.cancel();
    super.dispose();
  }

  /// Where the worker says it has carried out a notification's button.
  final _pressesDone = ReceivePort();

  /// A press made while the app is open is carried out in the background
  /// all the same, so nothing here knew a message had been deleted from
  /// the shade and the list went on showing it. The worker says so when it
  /// is done, and the lists are read again.
  ///
  /// Not while the app is away, as with a background pass; see
  /// [_listenForPassesDone]. Push's service keeps a hidden app alive, and
  /// each press carried out had it list every account's folders and resync
  /// the open list, with nobody to see either. Coming back to the front
  /// reads every list and the tree again.
  void _listenForPressesDone() {
    IsolateNameServer.removePortNameMapping(actionsDonePortName);
    IsolateNameServer.registerPortWithName(
      _pressesDone.sendPort,
      actionsDonePortName,
    );
    _pressesDone.listen((_) {
      _changedElsewhere();
      if (!mounted || _away) return;
      ref.invalidate(messagesProvider);
      ref.invalidate(foldersProvider);
      // A press with no signal is kept for later by the engine.
      unawaited(ref.read(waitingChangesProvider.notifier).changed());
    });
  }

  /// What was given up on of the changes kept for later, with what the
  /// server said: see [failedChangeSaid]. Ten seconds, not the usual few:
  /// a message is back in its folder, and the person should see why.
  void _sayGivenUp() {
    if (!mounted) return;
    final failed = ref.read(failedChangesProvider.notifier).take();
    if (failed.isEmpty) return;
    final index = ref.read(folderIndexProvider);
    String name(String? folderId) =>
        index[folderId]?.displayName ?? 'its folder';
    final said = [
      for (final f in failed)
        failedChangeSaid(
          f,
          from: name(f.fromFolderId),
          to: f.toFolderId == null ? null : name(f.toFolderId),
        ),
    ].join('\n');
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        duration: const Duration(seconds: 10),
        showCloseIcon: true,
        content: Text(said),
      ));
  }

  /// The app has come back to the front.
  ///
  /// The background pass writes new mail into the same database the lists
  /// read from, but a list already on screen holds what it read last time
  /// and has no idea anything changed. So the notification said "new
  /// message" and the list did not show it, until a manual sync. Every list
  /// and the folder counts are re-read here; against the cache that is
  /// cheap, and it is exactly what the pass just changed.
  ///
  /// A notification tapped while the app was running arrives the same way,
  /// so it is looked for again here rather than only at startup.
  ///
  /// Only after the app was really away, hidden or paused. Getting focus
  /// back is a resume too: the notification shade pushed back up, a system
  /// dialog dismissed, the app tapped again in split screen. Each of those
  /// listed every account's folders again, resynced the lists on screen and
  /// threw away what they had in hand, and in split screen that was every
  /// tap between the two apps. The cheap checks are made either way.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Asked only while it can be seen: in the background the background
    // sync has the mail, and a timer here would only keep a radio awake.
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      _asking?.cancel();
      _asking = null;
      _away = true;
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    final wasAway = _away;
    _away = false;
    ref.read(multiWindowModeProvider.notifier).refresh();
    _openLaunchMessage(reread: !wasAway);
    // A button pressed in the shade pulled down over the app is carried
    // out as the shade goes back up, not whenever WorkManager gets to it.
    // With nothing pressed this reads one folder and asks no server.
    _carryOutPressedButtons();
    // Back from Android's battery dialog or its settings, perhaps.
    ref.invalidate(batteryExemptProvider);
    if (!wasAway) return;
    _keepAsking();
    ref.invalidate(messagesProvider);
    ref.invalidate(foldersProvider);
    // Changes kept for later, sent now the app is looked at again, and
    // what the background gave up on said.
    unawaited(ref.read(waitingChangesProvider.notifier).sendIfWaiting());
    _restartStalledSync();
    unawaited(_wakeSnoozed());
    unawaited(_syncPhoneCalendars());
    unawaited(_sendToDuet());
    unawaited(_takeDuetMeetings());
    unawaited(ref.read(calendarKeeperProvider).keepUp());
    // Every six hours at most.
    unawaited(ref.read(passwordKeeperProvider).keepUp());
    _contactSyncOpened();
  }

  /// Hidden or paused since the app was last in front; see
  /// [didChangeAppLifecycleState].
  bool _away = false;

  /// Push or five-minute sync that Android stopped starts again here: see
  /// [restartStalledLiveSync].
  Future<void> _restartStalledSync() async {
    try {
      await restartStalledLiveSync(
        ref.read(syncStateStoreProvider),
        ref.read(backgroundSchedulerProvider),
      );
    } catch (e) {
      debugPrint('[myemail] could not restart background sync: $e');
    }
  }

  Timer? _asking;

  /// Ask every [AppShell.askEvery], from now.
  void _keepAsking() {
    _asking?.cancel();
    _asking = Timer.periodic(AppShell.askEvery, (_) => _askAgain());
  }

  void _askAgain() {
    if (!mounted) return;
    ref.read(listRefreshProvider.notifier).ping();
    // Changes kept while the server was out of reach, once a minute while
    // the app is in front, and after each background pass.
    unawaited(ref.read(waitingChangesProvider.notifier).sendIfWaiting());
    unawaited(_wakeSnoozed());
    unawaited(_syncPhoneCalendars());
    unawaited(_sendToDuet());
    unawaited(_takeDuetMeetings());
    // Every quarter hour at most.
    unawaited(ref.read(calendarKeeperProvider).keepUp());
    // Every six hours at most.
    unawaited(ref.read(passwordKeeperProvider).keepUp());
  }

  /// The Inboxes for Duet, sent while the app is in front, every five
  /// minutes at most; the background does it otherwise. Never throws.
  Future<void> _sendToDuet() => sendToDuetIfDue(
        ref.read(mailEngineProvider),
        ref.read(uiStateStoreProvider),
        ref.read(credentialStoreProvider),
      );

  /// The meetings Duet asked for, added while the app is in front, every
  /// five minutes at most; the background does it otherwise. The phone's
  /// zone is asked here, and kept for the background, which cannot ask: a
  /// whole day waits for it there. A meeting added is read back from its
  /// calendar, as after New meeting, and its reminder set. Never throws.
  Future<void> _takeDuetMeetings() async {
    // Taken before the waits: the shell may be gone by the time a meeting
    // is added.
    final engine = ref.read(mailEngineProvider);
    final ui = ref.read(uiStateStoreProvider);
    final secrets = ref.read(credentialStoreProvider);
    final notifier = ref.read(mailNotifierProvider);
    final refresh = ref.read(calendarRefreshProvider.notifier);
    final keeper = ref.read(calendarKeeperProvider);
    String? zone;
    try {
      zone = await ref.read(deviceCalendarProvider).timeZoneId();
    } catch (_) {
      // Then the one kept, as the background has it.
    }
    await takeDuetMeetingsIfDue(
      engine,
      ui,
      secrets,
      notifier,
      zone: zone,
      afterAdding: (accountId) async {
        refresh.now();
        keeper.meetingMail(accountId);
      },
    );
  }

  /// Microsoft calendars in the phone's calendar, brought up to date while
  /// the app is in front, every quarter hour at most; the background does
  /// it otherwise. Never throws.
  Future<void> _syncPhoneCalendars() => syncPhoneCalendarsIfDue(
        ref.read(mailEngineProvider),
        ref.read(uiStateStoreProvider),
        phone: ref.read(phoneCalendarProvider),
        every: const Duration(minutes: 15),
      );

  /// Snoozed mail whose time has come, back in its folder while the app is
  /// in front, and the background job set for the next due.
  Future<void> _wakeSnoozed() async {
    try {
      final engine = ref.read(mailEngineProvider);
      final scheduler = ref.read(backgroundSchedulerProvider);
      final woken = await engine.wakeSnoozed();
      if (woken > 0 && mounted) {
        ref.invalidate(messagesProvider);
        ref.invalidate(foldersProvider);
      }
      await scheduler.scheduleWake(await engine.nextSnoozeWake());
    } catch (e) {
      debugPrint('[myemail] snoozed mail not woken: $e');
    }
  }

  final _passesDone = ReceivePort();

  /// A background pass has written what it found: the lists on screen ask
  /// again, and see it. With push on, that is within seconds of the mail
  /// arriving, rather than at the next [AppShell.askEvery].
  ///
  /// Not while the app is away. Push's service keeps the app's process
  /// alive for hours, so its passes reached a hidden app too, which then
  /// listed every account's folders and resynced the open list after each
  /// of them, every minute: the background traffic twice over. Coming back
  /// to the front reads every list and the tree again, which sees what
  /// the passes wrote meanwhile.
  void _listenForPassesDone() {
    IsolateNameServer.removePortNameMapping(backgroundPassDonePortName);
    IsolateNameServer.registerPortWithName(
      _passesDone.sendPort,
      backgroundPassDonePortName,
    );
    _passesDone.listen((_) {
      _changedElsewhere();
      if (_away) return;
      _askAgain();
      // Just asked: the next of the app's own asks is a whole interval on,
      // not moments after this one.
      if (_asking != null) _keepAsking();
    });
  }

  /// The mailboxes changed in another isolate, said to the app's engine
  /// whether or not the app is in front: a folder listing begun before is
  /// not handed to an ask after; see HearsChangesElsewhere.
  void _changedElsewhere() {
    if (!mounted) return;
    if (ref.read(mailEngineProvider) case final HearsChangesElsewhere hears) {
      hears.changedElsewhere();
    }
  }

  final _calendarsReadAgain = ReceivePort();

  /// What the background read again for meeting mail, passed on to the
  /// calendar screens open at most once a minute for each account, the
  /// last of it once the minute is up.
  late final _calendarReadsShown = MeetingMailReads((accountId) {
    if (mounted) {
      ref.read(calendarReadAgainProvider.notifier).readAgain({accountId});
    }
  });

  /// The background has read accounts' calendars again for their meeting
  /// mail, and kept what it found (calendar idea #74): the calendar, My Day
  /// and the bar over the mail, where open, show it. The pass says it is
  /// done before this read, too soon for them to have it then. Not while
  /// the app is away, as with a pass: nothing is on screen.
  void _listenForCalendarsReadAgain() {
    IsolateNameServer.removePortNameMapping(calendarReadAgainPortName);
    IsolateNameServer.registerPortWithName(
      _calendarsReadAgain.sendPort,
      calendarReadAgainPortName,
    );
    _calendarsReadAgain.listen((accounts) {
      if (_away || accounts is! List) return;
      for (final id in accounts) {
        if (id is String) _calendarReadsShown.arrived(id);
      }
    });
  }

  /// Anything pressed on a notification and not yet done.
  ///
  /// WorkManager is what normally carries these out, but it decides when to
  /// run and can wait minutes. Opening the app is a better moment than
  /// most: it is exactly when somebody would notice that the message they
  /// deleted from the shade is still sitting there.
  ///
  /// The queue is taken rather than read, so this and the worker cannot
  /// both act on the same press. Afterwards the lists are re-read, because
  /// what just happened is a delete or a reply that the screen knows
  /// nothing about.
  Future<void> _carryOutPressedButtons() async {
    try {
      final result = await drainPendingNotificationActions(
        // The app's own engine and database, not a second connection to
        // the same file.
        open: () async => (
          NotificationActions(
            engine: ref.read(mailEngineProvider),
            accounts: ref.read(accountsProvider).value ?? const [],
            signatures: ref.read(signaturesProvider),
            deleteAnswered:
                ref.read(calendarPrefsProvider).deleteAnsweredInvites,
          ),
          () async {},
        ),
        report: (outcome, action) =>
            reportOutcome(outcome, action, pluginReady: true),
      );
      // Kept for later, or being done elsewhere by a drain that may not
      // finish: WorkManager waits for a connection, and looks again.
      if (result.leftOver) await runPendingNotificationActions();
      await ref.read(mailNotifierProvider).dropEmptySummaries();
      if (result.done == 0 || !mounted) return;
      ref.invalidate(messagesProvider);
      ref.invalidate(foldersProvider);
    } catch (_) {
      // The worker will find them still queued. Nothing to say here.
    }
  }

  /// Entering or leaving split screen changes the window's size, and
  /// whether a pulled message leaves the app.
  @override
  void didChangeMetrics() {
    if (!mounted) return;
    try {
      ref.read(multiWindowModeProvider.notifier).refresh();
    } on StateError {
      // The metrics also change as a test's window is reset, after the
      // providers have gone; nothing to refresh then.
    }
  }

  /// A tap on a new-mail notification launched the app. Select that message's
  /// folder and remember which message to open once the list arrives.
  ///
  /// [reread] when the lists were not read again on the way here. A tap on
  /// a notification over the app in front only takes focus away and gives
  /// it back. The worker stores the message before it posts the
  /// notification, but says its pass is done only after every account, and
  /// the list then waited for its own server: on the phone the message
  /// opened seconds later, and on the tablet the list, not holding it,
  /// landed on another message instead. Read again, the list has it from
  /// the device at once, and it is selected once it is there.
  Future<void> _openLaunchMessage({bool reread = false}) async {
    var payload = await ref.read(mailNotifierProvider).takeLaunchPayload();
    if (payload == null || !mounted) return;
    // Accept or Decline on an invitation's notification: the invitation is
    // opened like any message, and its card asks how the answer goes.
    if (NotificationActions.answerBegun(payload) case final begun?) {
      ref
          .read(askedAnswerProvider.notifier)
          .ask(begun.messageId, begun.response);
      payload = begun.messageId;
    }
    // A meeting's reminder: Join pressed, or the reminder tapped; or the
    // morning's agenda.
    if (MeetingRef.fromPayload(payload) case final meeting?) {
      if (MeetingRef.isJoin(payload)) {
        if (meeting.joinUrl case final url?) unawaited(joinMeeting(url));
      } else {
        unawaited(openMeeting(context, ref, meeting));
      }
      return;
    }
    if (calendarDayOf(payload) case final day?) {
      unawaited(CalendarScreen.open(context, day: day));
      return;
    }
    // A password's reminder: the account's settings, where it says when.
    if (passwordAccountOf(payload) case final accountId?) {
      final account = (ref.read(accountsProvider).value ?? const <Account>[])
          .where((a) => a.id == accountId)
          .firstOrNull;
      if (account != null) {
        unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => EditAccountScreen(account: account),
        )));
      }
      return;
    }
    // A follow-up's reminder for a message filed since it was set: where it
    // is now, or what is true where it cannot be opened. It opened the
    // folder the message had left, with nothing in it, and on the phone
    // nothing at all.
    final target =
        await ref.read(followUpsProvider.notifier).whereNow(payload);
    if (!mounted) return;
    final now = target.id;
    if (now == null) {
      final failed = target.failed;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          duration: kBottomMessage,
          content: Text(failed == null
              ? 'The message this reminder is about is no longer in its '
                  'account. It may have been deleted.'
              : 'The message this reminder is about has moved, and could '
                  'not be looked for: '
                  '${failed is ReadableError ? failed.message : failed}'),
        ));
      return;
    }
    payload = now;
    final String folderId;
    try {
      (folderId, _) = splitMessageId(payload);
    } on ArgumentError {
      return; // Not a message id. Opening the app was the whole effect.
    } on FormatException {
      return;
    }
    if (reread) {
      ref.invalidate(messagesProvider(folderId));
      try {
        await ref.read(messagesProvider(folderId).future);
      } catch (_) {
        // Selected all the same, as it always was.
      }
      if (!mounted) return;
    }
    ref.read(selectedFolderIdProvider.notifier).select(folderId);
    ref.read(selectedMessageIdProvider.notifier).select(payload);
    setState(() => _pendingMessageId = payload);
  }

  /// On the phone and medium layouts a message is its own screen, so the
  /// selection alone is not enough: something has to push it. The wide layout
  /// needs none of this, because its reading pane follows the selection.
  void _pushPendingIfResolved(double width, ReadingPanePosition position) {
    final pending = _pendingMessageId;
    if (pending == null) return;
    // A layout that already has a reading pane will show the message as soon
    // as the selection resolves, so pushing a screen on top of it would be a
    // second copy of the same message.
    if (AppShell.hasReadingPane(width, position)) {
      _pendingMessageId = null;
      return;
    }
    final message = ref.watch(selectedMessageProvider);
    if (message == null || message.id != pending) return;
    _pendingMessageId = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _pushMessage(context, message);
    });
  }

  @override
  Widget build(BuildContext context) {
    // First run: nothing configured yet, so the only sensible screen is the
    // one that adds an account.
    final accounts = ref.watch(accountsProvider);
    if (accounts.hasValue && accounts.value!.isEmpty) {
      return const AddAccountScreen(isFirstAccount: true);
    }

    final width = MediaQuery.sizeOf(context).width;
    final position = ref.watch(displayProvider).readingPane;
    _pushPendingIfResolved(width, position);

    // A reading pane needs room. Beside the list it needs a wide screen; under
    // the list it only needs the two-pane width, which is why a tablet in
    // portrait is the case Bottom exists for.
    // The ribbon goes with the screen, not with the pane. It is where the
    // button that moves the pane lives, so tying it to one position would let
    // a single press take the pane away and the way back with it.
    final ribbon = AppShell.hasRibbon(width);

    final Widget layout;
    if (width < AppShell.mediumBreakpoint) {
      layout = const _NarrowLayout();
    } else {
      layout = switch (position) {
        ReadingPanePosition.off => _MediumLayout(withRibbon: ribbon),
        ReadingPanePosition.bottom => _MediumLayout(
          readingPaneBelow: true,
          withRibbon: ribbon,
        ),
        // No room beside the list. Deliberately falls back to no pane rather
        // than stacking one: a phone held sideways is 600-ish wide and barely
        // 400 tall, and splitting that horizontally leaves two halves too short
        // to use. Bottom is there for anyone who wants the stack.
        ReadingPanePosition.right =>
          width >= AppShell.wideBreakpoint
              ? const _WideLayout()
              : const _MediumLayout(),
      };
    }
    // The keyboard commands sit above every layout, so a keyboard plugged
    // into a phone gets them too.
    return AppShortcuts(child: layout);
  }
}

/// [child], saying once when it is first on screen: a message along the
/// bottom is built only when its turn comes.
class _WhenShown extends StatefulWidget {
  const _WhenShown({required this.onShown, required this.child});

  final VoidCallback onShown;
  final Widget child;

  @override
  State<_WhenShown> createState() => _WhenShownState();
}

class _WhenShownState extends State<_WhenShown> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.onShown());
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

// -----------------------------------------------------------------------------

class _NarrowLayout extends ConsumerWidget {
  const _NarrowLayout();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // My Day over the mail (#76), from the shell's own context and ref:
    // the phone turned on its side lays the mail out anew, and this one
    // goes, with My Day still up and its taps to act somewhere.
    final shell = context.findAncestorStateOfType<_AppShellState>();
    void myDay() =>
        showMyDaySheet(shell?.context ?? context, shell?.ref ?? ref);
    // Where no account has a calendar there is nothing to show.
    final hasCalendar =
        !ref.watch(calendarAccountsProvider.select((l) => l.isEmpty));
    return Scaffold(
      appBar: AppBar(
        // Whose folder this is, under its name: with four Inboxes and the
        // tree in a drawer, "Inbox" alone does not say which. The usual 16
        // before it, and 4 after where the bar's 16 doubled the unread
        // count's own: a phone 360 wide needs the room for the calendar
        // beside Search (#98).
        titleSpacing: 0,
        title: Padding(
          padding: const EdgeInsetsDirectional.only(
            start: NavigationToolbar.kMiddleSpacing,
            end: 4,
          ),
          child: FolderHeading(
            nameStyle: Theme.of(context).textTheme.titleLarge,
            leastScale: 0.75,
          ),
        ),
        centerTitle: false,
        actions: [
          const FolderUnreadCount(),
          // Search is asked for rather than always there: a box above the
          // list was a row of mail's worth of a phone's screen.
          IconButton(
            tooltip: 'Search',
            icon: const Icon(Icons.search),
            onPressed: () => ref.read(searchOpenProvider.notifier).open(),
          ),
          // The calendar, one tap from the mail rather than through the
          // drawer (calendar idea #98). Held, today's and tomorrow's
          // meetings over the mail, as a tablet has them in its folder
          // pane (#76): the bar has no room for a button more, and a row
          // over the list would be a row of mail lost for good. View and
          // sort, beside it, has it too, where it can be seen.
          MailCalendarButton(onHold: hasCalendar ? myDay : null),
          // Sorting and what a row looks like, a tap from the list rather
          // than four taps into Settings. On screen while searching too,
          // because that is when the order matters most.
          IconButton(
            tooltip: 'View and sort',
            icon: const Icon(Icons.more_vert),
            onPressed: () =>
                showViewOptions(context, myDay: hasCalendar ? myDay : null),
          ),
        ],
      ),
      drawer: Drawer(
        child: SafeArea(
          // Builder gives a context below the Scaffold, so the drawer can be
          // closed through the Scaffold's own API rather than by popping
          // whatever happens to be on the navigator.
          child: Builder(
            builder: (drawerContext) => FolderTreePanel(
              onFolderSelected: (_) => Scaffold.of(drawerContext).closeDrawer(),
            ),
          ),
        ),
      ),
      body: MessageListPane(onOpen: (m) => _pushMessage(context, m)),
      floatingActionButton: const _ComposeButton(),
    );
  }
}

class _MediumLayout extends ConsumerWidget {
  const _MediumLayout({this.readingPaneBelow = false, this.withRibbon = false});

  /// Split the right-hand side into the list above and the message below,
  /// rather than opening a message as its own screen.
  final bool readingPaneBelow;

  /// A wide screen reaches this layout whenever the pane is below the list or
  /// switched off, and it keeps the command bar it would have had.
  final bool withRibbon;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            if (withRibbon) const Ribbon(),
            Expanded(child: _MediumPanes(readingPaneBelow: readingPaneBelow)),
          ],
        ),
      ),
      floatingActionButton: const _ComposeButton(),
    );
  }
}

class _MediumPanes extends ConsumerWidget {
  const _MediumPanes({required this.readingPaneBelow});

  final bool readingPaneBelow;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final myDay = ref.watch(myDayShownProvider);
        final showTree = ref.watch(folderPaneVisibleProvider) || myDay;
        final panes = ref.watch(paneWidthsProvider).fitted(
              constraints.maxWidth,
              hasReadingPane: false,
              hasTree: showTree,
            );
        final notifier = ref.read(paneWidthsProvider.notifier);
        return Row(
          children: [
            if (showTree) ...[
              _TreePane(width: panes.tree, myDay: myDay),
              PaneDivider(
                onDrag: notifier.dragTree,
                onReset: notifier.reset,
                label: 'Folder pane width',
              ),
            ],
            Expanded(
              child: Column(
                children: [
                  const _FolderTitleBar(),
                  Expanded(
                    child: readingPaneBelow
                        // Opening a message only changes what the pane
                        // below shows; there is nothing to push.
                        ? const MessageListPane(
                            onOpen: _noOpen,
                            filterBar: false,
                          )
                        : MessageListPane(
                            onOpen: (m) => _pushMessage(context, m),
                            filterBar: false,
                          ),
                  ),
                  if (readingPaneBelow) ...[
                    const Divider(height: 1),
                    const Expanded(flex: 2, child: _ReadingArea()),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Nothing to do: a layout with a reading pane shows the message by selecting
/// it. Named rather than a closure so the widget above can stay const.
void _noOpen(MailMessage message) {}

/// The reading pane's contents, wherever it is placed.
class _ReadingArea extends ConsumerWidget {
  const _ReadingArea();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final open = ref.watch(selectedMessageProvider);
    final nodes = ref.watch(paneFocusProvider);
    return open == null
        ? const _NothingOpen()
        : ReadingPane(
            key: ValueKey(open.id),
            message: open,
            focusNode: nodes.reading,
            onEscape: nodes.list.requestFocus,
            onPopOut: () => _pushMessage(context, open),
          );
  }
}

class _WideLayout extends ConsumerWidget {
  const _WideLayout();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            // Only this layout gets the ribbon. On a phone these actions live
            // where the thumb is; a tablet in landscape has a wide empty strip
            // at the top and a hand nowhere near the bottom of the screen.
            const Ribbon(),
            Expanded(child: _WidePanes()),
          ],
        ),
      ),
      floatingActionButton: const _ComposeButton(),
    );
  }
}

class _WidePanes extends ConsumerWidget {
  const _WidePanes();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final myDay = ref.watch(myDayShownProvider);
        final showTree = ref.watch(folderPaneVisibleProvider) || myDay;
        final panes = ref.watch(paneWidthsProvider).fitted(
              constraints.maxWidth,
              hasReadingPane: true,
              hasTree: showTree,
            );
        final notifier = ref.read(paneWidthsProvider.notifier);
        return Row(
          children: [
            if (showTree) ...[
              _TreePane(width: panes.tree, myDay: myDay),
              PaneDivider(
                onDrag: notifier.dragTree,
                onReset: notifier.reset,
                label: 'Folder pane width',
              ),
            ],
            SizedBox(
              width: panes.list,
              child: Column(
                children: [
                  const _FolderTitleBar(),
                  // Opening a message on the wide layout only changes which
                  // one the reading pane shows; there is nothing to push.
                  const Expanded(
                    child: MessageListPane(onOpen: _noOpen, filterBar: false),
                  ),
                ],
              ),
            ),
            PaneDivider(
              onDrag: notifier.dragList,
              onReset: notifier.reset,
              label: 'Message list width',
            ),
            const Expanded(child: _ReadingArea()),
          ],
        );
      },
    );
  }
}

/// What the reading pane shows before anything is chosen. On a tablet this is
/// a third of the screen, so it names the folder in view rather than leaving
/// the largest pane blank.
class _NothingOpen extends ConsumerWidget {
  const _NothingOpen();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final selectedId = ref.watch(effectiveSelectedFolderIdProvider);
    final folder = selectedId == null
        ? null
        : ref.watch(folderIndexProvider)[selectedId];
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.drafts_outlined,
            size: 40,
            color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
          ),
          const SizedBox(height: 12),
          Text(
            folder == null
                ? 'Select a message to read'
                : 'Select a message in ${folder.displayName}',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// The draggable edge between two panes.
///
/// It looks like the one-pixel divider it replaces but takes a wider slice of
/// the screen for the gesture, because a one-pixel drag target is unusable
/// with a finger and this is the layout a tablet is held in. Double-tapping
/// puts the panes back, since a divider has no undo.
class PaneDivider extends StatefulWidget {
  const PaneDivider({
    super.key,
    required this.onDrag,
    required this.onReset,
    required this.label,
  });

  final void Function(double delta) onDrag;
  final VoidCallback onReset;
  final String label;

  static const double hitWidth = PaneLayout.divider;

  @override
  State<PaneDivider> createState() => _PaneDividerState();
}

class _PaneDividerState extends State<PaneDivider> {
  bool _active = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _active = true),
      onExit: (_) => setState(() => _active = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (d) => widget.onDrag(d.delta.dx),
        onHorizontalDragStart: (_) => setState(() => _active = true),
        onHorizontalDragEnd: (_) => setState(() => _active = false),
        onDoubleTap: widget.onReset,
        child: Semantics(
          label: widget.label,
          child: SizedBox(
            width: PaneDivider.hitWidth,
            child: Center(
              child: Container(
                width: _active ? 3 : 1,
                color: _active
                    ? scheme.primary
                    : scheme.outlineVariant.withValues(alpha: 0.5),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// -----------------------------------------------------------------------------

class _TreePane extends StatelessWidget {
  const _TreePane({required this.width, this.myDay = false});

  final double width;

  /// Today's meetings in the folders' place: see [MyDayPane].
  final bool myDay;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: Material(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        child: myDay ? const MyDayPane() : const FolderTreePanel(),
      ),
    );
  }
}

/// The selected folder's name above the message list, where the phone's app
/// bar would otherwise show it, with the list's All / Unread / Filter and
/// By Date: beside the name where the list is wide enough, under it where
/// it is not (see [FolderBarLayout]).
class _FolderTitleBar extends ConsumerWidget {
  const _FolderTitleBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final folderId = ref.watch(effectiveSelectedFolderIdProvider);
    final folder = folderOnScreen(ref);
    final myDay = ref.watch(myDayShownProvider);
    final paneShown = ref.watch(folderPaneVisibleProvider) && !myDay;
    // The folders or My Day beside the list.
    final beside = paneShown || myDay;
    // Not while the list is selecting or searching, whose own bars take
    // the filters' place over it.
    final filtering = folderId != null &&
        !ref.watch(isSelectingProvider) &&
        !ref.watch(searchShownProvider);
    return Column(
      children: [
        FolderBarLayout(
          lineColor: DividerTheme.of(context).color ??
              theme.colorScheme.outlineVariant,
          lead: Padding(
            padding: const EdgeInsets.fromLTRB(8, 6, 0, 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Deliberately here rather than in the folder pane itself: a
                // button that lives on the pane disappears with it, and then
                // there is no way back. This bar is on screen either way.
                IconButton(
                  tooltip: paneShown ? 'Hide folders' : 'Show folders',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    paneShown
                        ? Icons.keyboard_double_arrow_left
                        : Icons.keyboard_double_arrow_right,
                    size: 20,
                  ),
                  onPressed: () {
                    // My Day has the folders' place: the folders come back.
                    if (myDay) {
                      ref.read(myDayShownProvider.notifier).set(false);
                      if (ref.read(folderPaneVisibleProvider)) return;
                    }
                    ref.read(folderPaneVisibleProvider.notifier).toggle();
                  },
                ),
                // New Outlook's My Day: today's meetings in the folder
                // pane's place. Here for the same reason, and on a tablet
                // held either way.
                IconButton(
                  key: const ValueKey('my-day-toggle'),
                  tooltip: myDay ? 'Hide My Day' : 'My Day',
                  visualDensity: VisualDensity.compact,
                  isSelected: myDay,
                  icon: const Icon(Icons.view_agenda_outlined, size: 20),
                  selectedIcon: const Icon(Icons.view_agenda, size: 20),
                  onPressed: () =>
                      ref.read(myDayShownProvider.notifier).toggle(),
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: FolderHeading(nameStyle: theme.textTheme.titleMedium),
                ),
              ],
            ),
          ),
          filters: filtering
              ? Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: ListFilterChoices(listId: folderId),
                )
              : null,
          sort: filtering
              ? const Padding(
                  padding: EdgeInsets.only(right: 6),
                  child: SortButton(),
                )
              : null,
          actions: Padding(
            padding: const EdgeInsets.fromLTRB(0, 6, 20, 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (folder != null && folder.unreadCount > 0)
                  Text(
                    '${folder.unreadCount} unread',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                IconButton(
                  tooltip: 'Search',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.search, size: 20),
                  onPressed: () => ref.read(searchOpenProvider.notifier).open(),
                ),
                // The calendar from here where no ribbon has it, a tablet
                // held upright (#98), and only with nothing beside the
                // list: the folders' foot has Calendar and My Day's date
                // opens it, and a window 600 wide left the folder's name
                // no room with the button there too.
                if (!AppShell.hasRibbon(MediaQuery.sizeOf(context).width) &&
                    !beside)
                  const MailCalendarButton(compact: true),
                IconButton(
                  tooltip: 'View and sort',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.more_vert, size: 20),
                  onPressed: () => showViewOptions(context),
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),
      ],
    );
  }
}

/// A message as its own screen, for the phone and medium layouts.
class MessageScreen extends StatelessWidget {
  const MessageScreen({super.key, required this.message});

  final MailMessage message;

  @override
  Widget build(BuildContext context) {
    // The shell's keys too, on this message rather than the selected one:
    // a route of its own, this screen is out of their reach.
    return AppShortcuts(
      message: message,
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            message.subject,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          centerTitle: false,
        ),
        body: ReadingPane(
          message: message,
          // Its own node: this screen may sit on top of the shell's pane.
          onEscape: () => Navigator.of(context).maybePop(),
        ),
      ),
    );
  }
}

void _pushMessage(BuildContext context, MailMessage message) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => MessageScreen(message: message)),
  );
}

/// New message, on every layout. Outlook puts it bottom-right and so does
/// every mail app; putting it anywhere else would be novelty for its own sake.
/// New meeting sits above it, smaller: the rarer of the two, and out of the
/// way of a thumb reaching for the first. It is drawn as a calendar with a
/// pencil, a pair with the pencil under it: since the top bar got a calendar
/// button of its own (3.17.0), a plain calendar here read as a second way
/// into the calendar.
class _ComposeButton extends ConsumerWidget {
  const _ComposeButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        // Two buttons on one screen need tags of their own, or the page
        // transition finds two heroes with the same one and refuses.
        FloatingActionButton.small(
          heroTag: 'new-meeting',
          tooltip: 'New meeting',
          onPressed: () => openNewMeeting(context, ref),
          child: const Icon(Icons.edit_calendar_outlined),
        ),
        const SizedBox(height: 12),
        FloatingActionButton(
          heroTag: 'new-message',
          tooltip: 'New message',
          onPressed: () =>
              openCompose(context, ref, kind: ComposeKind.newMessage),
          child: const Icon(Icons.edit_outlined),
        ),
      ],
    );
  }
}

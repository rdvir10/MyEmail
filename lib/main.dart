import 'dart:async';

import 'package:flutter/foundation.dart'
    show debugPrint, defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'data/app_put_away.dart';
import 'data/recent_log.dart';
import 'data/account_store.dart';
import 'data/cache/mail_database.dart';
import 'data/graph/graph_id_map.dart';
import 'data/graph/well_known_folder_store.dart';
import 'data/folder_list_store.dart';
import 'data/imap/cached_imap_engine.dart';
import 'data/mail_engine.dart';
import 'data/sample/sample_mail_engine.dart';
import 'data/notifications/android_mail_notifier.dart';
import 'data/notifications/mail_notifier.dart';
import 'data/secure_credential_store.dart';
import 'data/sync/background_allowance.dart';
import 'data/sync/background_worker.dart';
import 'data/sync/sync_state_store.dart';
import 'data/updates/apk_installer.dart';
import 'data/updates/update_service.dart';
import 'data/ui_state_store.dart';
import 'domain/sender_blocks.dart';
import 'data/widget/home_screen_surface.dart';
import 'data/contacts/contact_sync.dart';
import 'data/contacts/contact_sync_store.dart';
import 'data/contacts/device_contacts.dart';
import 'data/files/attachment_files.dart';
import 'data/files/draft_files.dart';
import 'data/files/file_bridge.dart';
import 'data/widget/widget_setup_channel.dart';
import 'data/widget/widget_state_store.dart';
import 'state/display_providers.dart';
import 'state/put_away_providers.dart';
import 'state/sync_providers.dart';
import 'state/update_providers.dart';
import 'state/providers.dart';
import 'state/attachment_providers.dart';
import 'state/contact_providers.dart';
import 'state/widget_providers.dart';
import 'theme/app_theme.dart';
import 'ui/common/text_size.dart';
import 'ui/shell/app_shell.dart';
import 'data/windows/window_opener.dart';
import 'domain/window_handoff.dart';
import 'state/window_providers.dart';
import 'state/message_transfer.dart';
import 'data/files/message_files.dart';
import 'data/print/message_printer.dart';
import 'data/speech/speech_engine.dart';
import 'state/read_aloud.dart';
import 'state/print_providers.dart';
import 'state/calendar_providers.dart';
import 'state/calendar_view_providers.dart'
    show internetCalendarReaderProvider;
import 'data/calendar/device_calendar.dart';
import 'data/ai/date_finder.dart';
import 'data/calendar/internet_calendars.dart' show FileInternetCalendars;
import 'state/date_providers.dart';
import 'state/meeting_alert_providers.dart';
import 'ui/shell/window_host.dart';
import 'ui/shell/file_drop_host.dart';
import 'ui/shell/mailbox_widget_keeper.dart';
import 'ui/widgets/mailbox_widget_setup.dart';

/// `flutter run --dart-define=MYEMAIL_SAMPLE=true` runs the sample engine on
/// a device, for UI work without touching a real mailbox.
const _forceSample = bool.fromEnvironment('MYEMAIL_SAMPLE');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // From here on the log is kept as well as printed, for Settings, About,
  // Recent log: the phone that is somewhere else can still show what it
  // has been doing.
  keepRecentLog();
  // Loaded before the first frame so the tree renders in its remembered shape
  // immediately rather than snapping into it a moment later.
  final prefs = await SharedPreferencesWithCache.create(
    cacheOptions: const SharedPreferencesWithCacheOptions(),
  );

  // The browser preview has no Keystore, no raw sockets and no SQLite, so it
  // always runs on sample data; Android talks to Gmail through the cache.
  // One instance, shared: the engine writes accounts through it and backup
  // reads them through the provider below. Two stores over the same
  // preferences would each hold their own idea of the list.
  final database = MailDatabase.open();
  final accountStore = PrefsAccountStore(prefs);
  // One for the app, as for the account store: contact sync's device id is
  // read from it by the engine, and everything else by the providers.
  final uiStateStore = PrefsUiStateStore(prefs);
  final credentialStore = SecureCredentialStore();

  // The browser preview has no WorkManager and no notification channel, so it
  // keeps the recording fake and never schedules anything.
  final onAndroid =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  // A notification's buttons never come through here. None of them brings
  // the app forward, and Android delivers such a press to a background
  // isolate whether the app is open or not (see
  // notificationActionEntryPoint); the worker that carries it out tells
  // [AppShell], which re-reads the lists.
  final MailNotifier notifier =
      onAndroid ? AndroidMailNotifier() : FakeMailNotifier(permitted: false);

  final MailEngine engine = (kIsWeb || _forceSample)
      ? SampleMailEngine()
      : CachedImapEngine(
          accountStore: accountStore,
          credentialStore: credentialStore,
          cache: DriftCacheStore(database),
          // The same database: Graph message numbering lives beside the
          // cache it exists to key, and two connections to one file would be
          // two views of the same rows.
          graphIdMap: DriftGraphIdMap(database),
          // Contact sync's records, in the same file for the same reason:
          // without it they would be forgotten at every restart.
          contactSyncStore: DriftContactSyncStore(database),
          // This device's own id, for the claim that says it syncs.
          contactSyncDeviceId: () => ContactSync.deviceIdIn(uiStateStore),
          folderLists: PrefsFolderListStore(prefs),
          wellKnownFolders: PrefsWellKnownFolderStore(prefs),
          // Mail read, filed or deleted here takes its notification with it.
          onMessagesHandled: (handled) => unawaited(notifier.withdraw(handled)),
          // A change the server could not be reached for, sent when there
          // is a network even if the app is closed by then.
          onChangesWaiting: () => unawaited(
              scheduleWaitingChanges().catchError((Object _) {})),
          // The store the settings write it to, read as each Inbox syncs.
          senderBlocks: () => SenderBlocks.fromJsonString(
            prefs.getString(UiStateKeys.senderBlocks),
          ),
        );

  final syncState = PrefsSyncStateStore();

  // A second window: this copy of the app was opened to show one thing.
  // Decided before anything that belongs to the main window — background
  // sync, notifications, widgets — because a window is not the app, and a
  // second copy scheduling the same work would double it.
  final window = await windowRequestFromRoute(
    WidgetsBinding.instance.platformDispatcher.defaultRouteName,
  );

  if (onAndroid && window == null) {
    // The channel has to exist before the background isolate posts to it, and
    // the schedule has to match what the settings screen says. Doing both here
    // also repairs the case where Android dropped the work while the app was
    // not running.
    //
    // Caught, not allowed to propagate: this runs before runApp, so anything
    // thrown here is an app that does not start. A mail client that will not
    // open because the notification channel failed is a far worse outcome
    // than one whose notifications are not working, and the Notifications
    // screen is where the second is noticed and retried.
    try {
      await notifier.ensureReady();
      // Without restarting a live worker already running: see [restart].
      await applyBackgroundSchedule(
        await syncState.readPrefs(),
        restart: false,
      );
      // Unless Android stopped it or refused it its foreground service,
      // which a worker it started again on its own may have been. Now, with
      // the app on screen, is when Android allows one.
      await restartStalledLiveSync(syncState, const WorkManagerScheduler());
    } catch (e, stack) {
      debugPrint('[myemail] notification setup failed at startup: $e');
      debugPrint('$stack');
    }
  }

  // Android opens the app with a configure intent when a home-screen widget
  // is dropped, and expects to be told which mailbox it ended up showing.
  // Read before runApp because it decides what the first screen is.
  final widgetToSetUp = window == null ? await widgetAwaitingSetup() : null;

  runApp(
    ProviderScope(
      // Nothing is asked again by Riverpod itself. It asked ten times more
      // over half a minute, a spinner on the screen throughout: a search
      // that failed ran every folder's search again each time, and a list
      // opened offline with nothing cached waited the whole half minute to
      // say so. What can usefully be tried again offers Try again; a list
      // that failed is also built again at the next minute's ask while it
      // is on screen, and everything is read again when the app comes back.
      retry: (_, _) => null,
      overrides: [
        uiStateStoreProvider.overrideWithValue(uiStateStore),
        accountStoreProvider.overrideWithValue(accountStore),
        credentialStoreProvider.overrideWithValue(credentialStore),
        mailEngineProvider.overrideWithValue(engine),
        mailNotifierProvider.overrideWithValue(notifier),
        syncStateStoreProvider.overrideWithValue(syncState),
        if (onAndroid) ...[
          backgroundSchedulerProvider
              .overrideWithValue(const WorkManagerScheduler()),
          backgroundAllowanceProvider
              .overrideWithValue(const AndroidBackgroundAllowance()),
        ],
        installedVersionProvider
            .overrideWithValue(const PackageInstalledVersion()),
        if (onAndroid) ...[
          appPutAwayProvider.overrideWithValue(appPutAwayEvents()),
          windowOpenerProvider.overrideWithValue(const AndroidWindowOpener()),
          messageFilesProvider.overrideWithValue(const DiskMessageFiles()),
          messagePrinterProvider.overrideWithValue(const AndroidMessagePrinter()),
          speechEngineProvider.overrideWithValue(AndroidSpeechEngine()),
          deviceCalendarProvider.overrideWithValue(const AndroidDeviceCalendar()),
          dateFinderProvider.overrideWithValue(const AndroidDateFinder()),
          calendarKeeperProvider.overrideWith(AppCalendarKeeper.new),
          internetCalendarReaderProvider
              .overrideWithValue(FileInternetCalendars()),
          fileBridgeProvider.overrideWithValue(platformFileBridge()),
          deviceContactsProvider.overrideWithValue(platformDeviceContacts()),
          attachmentFilesProvider
              .overrideWithValue(const DiskAttachmentFiles()),
          draftFilesProvider.overrideWithValue(const DiskDraftFiles()),
          pictureShrinkerProvider.overrideWith(
            (ref) => DevicePictureShrinker(ref.watch(fileBridgeProvider)),
          ),
          releaseFeedProvider.overrideWithValue(HttpReleaseFeed()),
          apkInstallerProvider.overrideWithValue(AndroidApkInstaller()),
          homeScreenSurfaceProvider
              .overrideWithValue(const AndroidHomeScreenSurface()),
          widgetStateStoreProvider
              .overrideWithValue(PrefsWidgetStateStore()),
        ],
      ],
      child: MyEmailApp(widgetToSetUp: widgetToSetUp, window: window),
    ),
  );
}

class MyEmailApp extends ConsumerStatefulWidget {
  const MyEmailApp({super.key, this.widgetToSetUp, this.window});

  /// The home-screen widget Android is waiting to hear about, if the app was
  /// opened by placing one.
  final String? widgetToSetUp;

  /// What this copy of the app is a window for, when it is one.
  final WindowRequest? window;

  @override
  ConsumerState<MyEmailApp> createState() => _MyEmailAppState();
}

class _MyEmailAppState extends ConsumerState<MyEmailApp> {
  /// So a widget placed while the app was already running can be set up
  /// without main() running again. See listenForWidgetSetup.
  final _navigator = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    listenForWidgetSetup((appWidgetId) {
      _navigator.currentState?.push(
        MaterialPageRoute<void>(
          builder: (_) => MailboxWidgetSetup(appWidgetId: appWidgetId),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final widgetToSetUp = widget.widgetToSetUp;
    return MaterialApp(
      navigatorKey: _navigator,
      title: 'MyEmail',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      // Settings, View, Theme: as Android is unless chosen otherwise.
      themeMode: ref.watch(displayProvider.select((d) => d.theme.mode)),
      // Above the navigator, so dialogs and sheets are sized with the rest.
      builder: (context, child) =>
          AppTextSize(child: child ?? const SizedBox.shrink()),
      home: switch ((widget.window, widgetToSetUp)) {
        (final WindowRequest request, _) =>
          FileDropHost(child: WindowHost(request: request)),
        (null, final String appWidgetId) =>
          MailboxWidgetSetup(appWidgetId: appWidgetId),
        (null, null) =>
          const FileDropHost(child: MailboxWidgetKeeper(child: AppShell())),
      },
    );
  }
}

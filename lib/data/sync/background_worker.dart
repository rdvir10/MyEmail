import 'dart:async';
import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:myemail_power/myemail_power.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';

import '../../domain/account.dart';
import '../../domain/folder_role.dart';
import '../../domain/mail_folder.dart';
import '../../domain/sender_blocks.dart';
import '../ui_state_store.dart';
import '../../domain/sync_prefs.dart';
import '../account_store.dart';
import '../calendar/calendar_upkeep.dart';
import '../calendar/internet_calendars.dart';
import '../calendar/phone_calendar_sync.dart';
import '../duet/duet_meetings.dart';
import '../duet/duet_uploader.dart';
import '../cache/mail_database.dart';
import '../graph/graph_id_map.dart';
import '../graph/well_known_folder_store.dart';
import '../folder_list_store.dart';
import '../imap/cached_imap_engine.dart';
import '../mail_engine.dart';
import '../notifications/android_mail_notifier.dart';
import '../notifications/mail_notifier.dart';
import '../secure_credential_store.dart';
import 'pass_signal.dart';
import '../widget/home_screen_surface.dart';
import '../widget/mailbox_widgets.dart';
import '../widget/widget_state_store.dart';
import '../notifications/notification_action_isolate.dart';
import '../notifications/pending_actions.dart';
import 'background_sync.dart';
import 'live_sync.dart';
import 'sync_state_store.dart';

/// Scheduling the periodic pass, and the entry point Android calls into.
///
/// The part to understand before changing anything here: [_dispatcher] does
/// not run in the app's isolate. Android starts a *second* Dart isolate for
/// it, which shares nothing with the running app — no providers, no widget
/// tree, no open database, not even the plugin registrations. Everything it
/// needs is rebuilt from the platform, and everything it produces has to go
/// back through the platform for the app to see it. That is why the engine is
/// constructed from scratch below rather than passed in, and why the state
/// store reads through to shared preferences rather than caching.

// These keep the old name after the rename to MyEmail on purpose. A unique
// name is how WorkManager recognises work it already has; changing one leaves
// the old job enqueued alongside the new, which is two things checking mail
// and every message arriving twice.
const _taskName = 'mailtree.new-mail';
const _uniqueName = 'mailtree.new-mail.periodic';

/// The foreground modes. A separate task and name from the periodic one so
/// that switching modes cancels the old shape rather than leaving both
/// running, which is the failure that shows up as double notifications.
const _liveTaskName = 'mailtree.live';
const _liveUniqueName = 'mailtree.live.foreground';

/// Carrying out a notification button that was pressed.
///
/// Its own task because it has nothing to do with checking for mail and must
/// run whatever the sync settings say: somebody pressed Delete, and that is
/// not something to hold until the next scheduled pass.
const _actionsTaskName = 'mailtree.notification-actions';
const _actionsUniqueName = 'mailtree.notification-actions.pending';

/// Another look at presses the first could not finish: offline, failing,
/// or held by a drain that may yet die. Its own name, so its growing
/// backoff never stands in front of a new press; see
/// [runPendingNotificationActions].
const _actionsRetryName = 'mailtree.notification-actions.retry';

/// Bringing snoozed mail back at its time: one job, replaced by each
/// snooze and each wake with the next time due.
const _wakeTaskName = 'mailtree.wake-snoozed';
const _wakeUniqueName = 'mailtree.wake-snoozed.next';

/// Sending the changes kept for later, made while a server was out of
/// reach: see [scheduleWaitingChanges].
const _changesTaskName = 'mailtree.waiting-changes';
const _changesUniqueName = 'mailtree.waiting-changes.next';

/// The ongoing notification the foreground service is legally required to
/// show. Its own channel, set to the lowest importance Android allows for a
/// foreground service, so it sits silently at the bottom of the shade instead
/// of announcing itself next to actual mail.
const _serviceChannelId = 'mailtree.sync-service';
const _serviceChannelName = 'Background sync';

/// Keeping Android's schedule in step with the preferences.
///
/// A port, not a free function, for one reason: every caller is a settings
/// change, and a settings change has to be testable without a phone. The real
/// one talks to WorkManager; tests and the browser preview record instead.
abstract class BackgroundScheduler {
  Future<void> apply(SyncPrefs prefs);

  /// Snoozed mail due back at [at]: a job then, in place of any waiting.
  /// Null takes it away, with nothing snoozed.
  Future<void> scheduleWake(DateTime? at);
}

class WorkManagerScheduler implements BackgroundScheduler {
  const WorkManagerScheduler();

  @override
  Future<void> apply(SyncPrefs prefs) => applyBackgroundSchedule(prefs);

  @override
  Future<void> scheduleWake(DateTime? at) => scheduleSnoozeWake(at);
}

/// Records what it was asked to do. The default outside Android.
class FakeBackgroundScheduler implements BackgroundScheduler {
  final List<SyncPrefs> applied = [];

  @override
  Future<void> apply(SyncPrefs prefs) async => applied.add(prefs);

  /// Every wake asked for, the last being what is waiting.
  final List<DateTime?> wakes = [];

  @override
  Future<void> scheduleWake(DateTime? at) async => wakes.add(at);

  SyncPrefs? get last => applied.isEmpty ? null : applied.last;
}

/// Set up WorkManager and bring the schedule in line with [prefs].
///
/// Called at startup and again whenever the settings change, so a schedule
/// left over from a previous run is always either updated or cancelled.
///
/// [restart] replaces a live worker that is already running, which a change
/// of mode needs. Startup passes false: the settings have not changed, and
/// replacing the worker there cut it off mid-pass every time the app was
/// opened, after it had moved the notification mark and before it posted,
/// so that mail was never announced.
Future<void> applyBackgroundSchedule(
  SyncPrefs prefs, {
  bool restart = true,
}) async {
  if (!_supported) return;
  await Workmanager().initialize(backgroundCallbackDispatcher);

  // Always clear the shape we are not in. Leaving the other one enqueued is
  // how a mode change turns into two things checking mail at once.
  if (!prefs.syncs || prefs.mode.needsForegroundService) {
    await Workmanager().cancelByUniqueName(_uniqueName);
  }
  if (!prefs.syncs || !prefs.mode.needsForegroundService) {
    await Workmanager().cancelByUniqueName(_liveUniqueName);
  }
  if (!prefs.syncs) return;

  if (prefs.mode.needsForegroundService) {
    await _startLiveWorker(prefs, policy: liveWorkPolicy(restart: restart));
    return;
  }

  await _registerPeriodicPass(prefs.interval);
}

/// The occasional check, every [frequency].
///
/// Also where push falls back to when Android refuses its foreground
/// service, until the app is opened and can start it again.
Future<void> _registerPeriodicPass(Duration frequency) async {
  await Workmanager().registerPeriodicTask(
    _uniqueName,
    _taskName,
    frequency: frequency,
    // `update` rather than `keep`: with `keep`, changing the interval in
    // settings would leave the old one running and the screen would be lying.
    existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
    constraints: Constraints(
      networkType: NetworkType.connected,
      // Not `requiresCharging`, which would mean no mail all day. Battery-not-low
      // is the right stopping point: a phone about to die should not be opening
      // IMAP connections.
      requiresBatteryNotLow: true,
    ),
    backoffPolicy: BackoffPolicy.exponential,
    backoffPolicyDelay: const Duration(minutes: 5),
  );
}

Future<void> cancelBackgroundSchedule() async {
  if (!_supported) return;
  await Workmanager().cancelByUniqueName(_uniqueName);
  await Workmanager().cancelByUniqueName(_liveUniqueName);
}

/// How to enqueue the live worker when one may already be there.
///
/// `replace` for a change, so changing from five-minute to push does not
/// leave the previous worker running alongside the new one. `keep`
/// otherwise, so one that is running is left to run.
@visibleForTesting
ExistingWorkPolicy liveWorkPolicy({required bool restart}) =>
    restart ? ExistingWorkPolicy.replace : ExistingWorkPolicy.keep;

/// Start (or replace) the long-running foreground worker.
///
/// A one-off rather than a periodic task, because what is wanted is one
/// process that stays alive and loops, not a job that runs and exits; see
/// [_runLive]. [after] holds the start back, for a worker handing over
/// after it failed.
///
/// Best started from the app while it is on screen. Android refuses a
/// foreground service started from the background unless MyEmail is exempt
/// from battery optimisation, and a worker without one falls back to
/// occasional checks until the app is next opened.
Future<void> _startLiveWorker(
  SyncPrefs prefs, {
  Duration? after,
  ExistingWorkPolicy policy = ExistingWorkPolicy.replace,
}) async {
  await Workmanager().registerOneOffTask(
    _liveUniqueName,
    _liveTaskName,
    inputData: {'mode': prefs.mode.name},
    initialDelay: after,
    existingWorkPolicy: policy,
    constraints: Constraints(
      networkType: NetworkType.connected,
      requiresBatteryNotLow: true,
    ),
    backoffPolicy: BackoffPolicy.linear,
    backoffPolicyDelay: const Duration(minutes: 1),
    foregroundServiceConfig: ForegroundServiceConfig(
      notificationTitle: 'MyEmail',
      notificationText: prefs.mode == SyncMode.realtime
          ? 'Watching for new mail'
          : 'Checking for mail every 5 minutes',
      notificationChannelId: _serviceChannelId,
      notificationChannelName: _serviceChannelName,
      notificationId: 424242,
      foregroundServiceType: ForegroundServiceType.dataSync,
    ),
  );
}

/// Android only. The browser preview has no WorkManager, and calling into it
/// there throws on a missing plugin rather than failing quietly.
bool get _supported =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

/// Ask for everything waiting in the queue to be carried out.
///
/// `append`, not `replace`: two presses in quick succession must both be
/// done, and replacing the job would drop the first one's work on the floor
/// even though its entry is still in the queue. (The plugin makes it
/// APPEND_OR_REPLACE, which drops a job that had already failed when the
/// next is added; one that fails while the next waits behind it takes that
/// one down with it, which is why a press also schedules a retry.)
///
/// This job always succeeds, whatever it could not finish: what is left
/// goes to the retry job instead. Retrying here put the chain into
/// WorkManager's backoff, and every press made after it waited behind a
/// gap that grew by half a minute a try, to five hours.
Future<void> runPendingNotificationActions() async {
  if (!_supported) return;
  await Workmanager().initialize(backgroundCallbackDispatcher);
  await Workmanager().registerOneOffTask(
    _actionsUniqueName,
    _actionsTaskName,
    existingWorkPolicy: ExistingWorkPolicy.append,
    constraints: Constraints(networkType: NetworkType.connected),
  );
}

/// Look again in a minute, and then as WorkManager's backoff says: a minute
/// more each time, not doubling, because a press left behind a retry that is
/// already waiting waits as long as it does. `keep`: one retry waiting is
/// enough, and replacing one that is running would cut it off mid-press; a
/// running one looks at the whole queue again before it calls itself done.
Future<void> scheduleNotificationActionsRetry() async {
  if (!_supported) return;
  await Workmanager().registerOneOffTask(
    _actionsRetryName,
    _actionsTaskName,
    inputData: {'retry': true},
    initialDelay: const Duration(minutes: 1),
    existingWorkPolicy: ExistingWorkPolicy.keep,
    constraints: Constraints(networkType: NetworkType.connected),
    backoffPolicy: BackoffPolicy.linear,
    backoffPolicyDelay: const Duration(minutes: 1),
  );
}

/// A job at [at] that brings snoozed mail back, in place of any waiting
/// unless [at] has gone by (see [snoozeWakePolicy]); null takes it away.
/// WorkManager keeps to the time as Android lets it, which in deep sleep
/// can be some minutes late; the regular passes, and the app coming to the
/// front, bring it back too.
Future<void> scheduleSnoozeWake(DateTime? at) async {
  if (!_supported) return;
  await Workmanager().initialize(backgroundCallbackDispatcher);
  if (at == null) {
    await Workmanager().cancelByUniqueName(_wakeUniqueName);
    return;
  }
  final now = DateTime.now();
  final wait = at.difference(now);
  await Workmanager().registerOneOffTask(
    _wakeUniqueName,
    _wakeTaskName,
    initialDelay: wait.isNegative ? Duration.zero : wait,
    existingWorkPolicy: snoozeWakePolicy(at, now: now),
    constraints: Constraints(networkType: NetworkType.connected),
    backoffPolicy: BackoffPolicy.linear,
    backoffPolicyDelay: const Duration(minutes: 5),
  );
}

/// How [scheduleSnoozeWake] enqueues the job for [at] where one may be
/// there already.
///
/// A time ahead is the next due, in place of any job waiting. A time gone
/// by is a snooze not brought back yet, and the job for it may be waiting
/// out its backoff (see [wakeAndAskAgain]): kept, as the app asks for the
/// job every minute while it is in front, and replaced, the job ran again
/// at once.
@visibleForTesting
ExistingWorkPolicy snoozeWakePolicy(DateTime at, {required DateTime now}) =>
    at.isAfter(now) ? ExistingWorkPolicy.replace : ExistingWorkPolicy.keep;

/// Send the changes kept for later (see `KeepsChangesForLater`) once Android
/// sees a network, and again after a minute, two, three, for as long as
/// the server still does not answer: the job fails while any wait, and
/// WorkManager's backoff brings it back.
///
/// The app sends them while it is in front, and every background pass
/// before it syncs; this is for when neither is running, sync set to
/// manual or the app put away. `keep`: one job waiting is enough, and one
/// running looks at the whole table again before it says it is done.
Future<void> scheduleWaitingChanges() async {
  if (!_supported) return;
  await Workmanager().initialize(backgroundCallbackDispatcher);
  await Workmanager().registerOneOffTask(
    _changesUniqueName,
    _changesTaskName,
    // Past the time the changes are held for their Undo.
    initialDelay: CachedImapEngine.holdFor + const Duration(seconds: 5),
    existingWorkPolicy: ExistingWorkPolicy.keep,
    constraints: Constraints(networkType: NetworkType.connected),
    backoffPolicy: BackoffPolicy.linear,
    backoffPolicyDelay: const Duration(minutes: 1),
  );
}

/// For an engine made in the background: changes it keeps for later are
/// sent by [scheduleWaitingChanges]'s job.
void _askForWaitingChanges() => unawaited(scheduleWaitingChanges()
    .catchError((Object e) => debugPrint('[myemail] could not schedule the '
        'changes waiting: $e')));

/// The job [scheduleWaitingChanges] asks for.
Future<bool> _runWaitingChanges() async {
  DartPluginRegistrant.ensureInitialized();
  MailDatabase? database;
  CachedImapEngine? engine;
  try {
    final prefs = await SharedPreferencesWithCache.create(
      cacheOptions: const SharedPreferencesWithCacheOptions(),
    );
    database = MailDatabase.open();
    engine = CachedImapEngine(
      accountStore: PrefsAccountStore(prefs),
      credentialStore: SecureCredentialStore(),
      cache: DriftCacheStore(database),
      folderLists: PrefsFolderListStore(prefs),
      wellKnownFolders: PrefsWellKnownFolderStore(prefs),
      graphIdMap: DriftGraphIdMap(database),
    );
    final sent = await engine.sendWaitingChanges();
    // The app, if it is open, shows what changed.
    if (sent.sent > 0 || sent.failed > 0) announceBackgroundPassDone();
    if (sent.waiting > 0) {
      debugPrint('[myemail] ${sent.waiting} changes still waiting for a '
          'server');
    }
    return sent.waiting == 0;
  } catch (e, stack) {
    debugPrint('[myemail] changes waiting not sent: $e\n$stack');
    return false;
  } finally {
    await engine?.close();
    await database?.close();
  }
}

/// The wake job: what is due back, and the job again for the next.
Future<bool> _runWake() async {
  DartPluginRegistrant.ensureInitialized();
  MailDatabase? database;
  CachedImapEngine? engine;
  try {
    final prefs = await SharedPreferencesWithCache.create(
      cacheOptions: const SharedPreferencesWithCacheOptions(),
    );
    database = MailDatabase.open();
    final woke = engine = CachedImapEngine(
      accountStore: PrefsAccountStore(prefs),
      credentialStore: SecureCredentialStore(),
      cache: DriftCacheStore(database),
      folderLists: PrefsFolderListStore(prefs),
      wellKnownFolders: PrefsWellKnownFolderStore(prefs),
      graphIdMap: DriftGraphIdMap(database),
      onChangesWaiting: _askForWaitingChanges,
    );
    return await wakeAndAskAgain(
      woke,
      schedule: scheduleSnoozeWake,
      // Said here, at the snooze's time: see BackgroundSync.announceWoken.
      announce: (woken) => BackgroundSync(
        engine: woke,
        notifier: AndroidMailNotifier(),
        state: PrefsSyncStateStore(),
        inMeeting: (now) =>
            inMeetingFromKept(woke, PrefsUiStateStore(prefs), now),
      ).announceWoken(woken),
    );
  } catch (e, stack) {
    debugPrint('[myemail] snoozed mail not woken: $e\n$stack');
    return false;
  } finally {
    await engine?.close();
    await database?.close();
  }
}

/// The wake job's work once it has an engine: what is due brought back,
/// handed to [announce], and [schedule] asked for the next due. True when
/// it is done; false has WorkManager bring the job back after its backoff.
///
/// One still due once it has been tried could not be brought back: the
/// sign-in has lapsed, Snoozed has gone, the server refused the move, or
/// the snooze's own move is still waiting to be sent. Asked for again at a
/// time gone by, the job ran again at once and failed the same way, for as
/// long as the phone had a network. Failed, it comes back in five minutes,
/// then ten, and so on; the background passes and the app look meanwhile.
@visibleForTesting
Future<bool> wakeAndAskAgain(
  MailEngine engine, {
  required Future<void> Function(DateTime? at) schedule,
  Future<void> Function(List<String> woken)? announce,
  DateTime Function()? now,
}) async {
  final woken = await wakeSnoozedMail(engine);
  if (woken.isNotEmpty) {
    debugPrint('[myemail] ${woken.length} snoozed back');
    await announce?.call(woken);
    announceBackgroundPassDone();
  }
  final next = await engine.nextSnoozeWake();
  if (next != null && !next.isAfter((now ?? DateTime.now)())) {
    debugPrint('[myemail] snoozed mail still due: the job comes back later');
    return false;
  }
  await schedule(next);
  return true;
}

@pragma('vm:entry-point')
void backgroundCallbackDispatcher() {
  Workmanager().executeTask(
    (task, inputData) async {
      return switch (task) {
        _taskName => _runOnePass(),
        _liveTaskName => _runLive(inputData),
        _actionsTaskName =>
          _runPendingActions(retry: inputData?['retry'] == true),
        _wakeTaskName => _runWake(),
        _changesTaskName => _runWaitingChanges(),
        _ => Future.value(true),
      };
    },
    onTaskStopped: (task, _) async {
      if (task == _liveTaskName) await _liveStop?.stop();
      if (task == _actionsTaskName) await _actionsStop?.stop();
    },
  );
}

/// The running actions drain's stop, while there is one.
_ActionsStop? _actionsStop;

/// Android stopping the actions job: a lost connection, or its time up.
///
/// The drain finishes the press in hand, if it can within [grace], and
/// claims no more; the rest stay in the queue, unclaimed, for the retry.
/// Without this the engine was torn down mid-press and the presses it had
/// claimed sat untouched.
class _ActionsStop {
  static const grace = Duration(seconds: 8);

  var requested = false;
  Future<void> _finished = Future<void>.value();

  Future<T> guard<T>(Future<T> drain) {
    _finished = drain.then<void>((_) {}, onError: (Object _) {});
    return drain;
  }

  Future<void> stop() async {
    requested = true;
    await _finished.timeout(grace, onTimeout: () {});
  }
}

/// The running live worker's stop, while there is one.
LiveWorkerStop? _liveStop;

/// Android stopping the live worker: replaced by a change of mode, or out
/// of its time.
///
/// The loop is told, finishes the pass it is on rather than being cut off
/// mid-write, and ends. WorkManager tears the worker down as soon as its
/// stop handler returns, so [stop] waits for the loop, but only for
/// [grace]: a worker that will not stop is stopped anyway.
class LiveWorkerStop {
  LiveWorkerStop({this.grace = const Duration(seconds: 10)});

  final Duration grace;
  final _signal = Completer<void>();
  Future<void> _finished = Future<void>.value();

  /// For [LiveSyncLoop.stopSignal].
  Future<void> get signal => _signal.future;

  /// Run the loop under this stop, so [stop] can wait for it.
  Future<T> guard<T>(Future<T> loop) {
    _finished = loop.then<void>((_) {}, onError: (Object _) {});
    return loop;
  }

  Future<void> stop() async {
    if (!_signal.isCompleted) _signal.complete();
    await _finished.timeout(grace, onTimeout: () {});
  }
}

/// Whether a live worker whose loop has ended falls back to occasional
/// checks.
///
/// Only when it lost its foreground service while the settings still ask
/// for one. Starting another worker from here would be refused in the same
/// way, and a worker Android stopped needs nothing: it stopped it for a new
/// one already enqueued in its place, or because it ran out of time, which
/// opening the app starts again.
@visibleForTesting
bool fallsBack(LiveSyncOutcome outcome, SyncPrefs current) =>
    outcome.lostForeground && current.mode.needsForegroundService;

/// What the loop asks after each pass: does the worker still have its
/// foreground service?
///
/// The first time, it waits up to [grace] for one. WorkManager asks Android
/// for the service as the worker starts, and it comes up a moment after;
/// a worker checking too early would take itself for refused.
///
/// Why this is asked at all. When Android refuses the service, which it
/// does to a worker started from the background unless MyEmail is exempt
/// from battery optimisation, WorkManager still counts the worker as
/// foreground work and ignores Android's stop. The worker then lives on
/// with no service and no job: frozen between Android's rationed job slots
/// on a Pixel, so mail from a Microsoft account arrived twenty minutes late
/// or more; waking every ten seconds with its network cut on a Samsung,
/// until Android killed it for the battery it was using.
@visibleForTesting
Future<bool> Function() foregroundCheck(
  Future<bool> Function() running, {
  Duration grace = const Duration(seconds: 15),
  Duration poll = const Duration(seconds: 1),
  Future<void> Function(Duration)? sleep,
}) {
  final wait = sleep ?? (d) => Future<void>.delayed(d);
  var first = true;
  return () async {
    if (!first) return running();
    first = false;
    for (var waited = Duration.zero;; waited += poll) {
      if (await running()) return true;
      if (waited >= grace) return false;
      await wait(poll);
    }
  };
}

/// Carry out the notification buttons that are waiting.
///
/// A press job ([retry] false) always succeeds and leaves what it could not
/// finish to the retry job. The retry job returns false while anything is
/// left, so WorkManager comes back with its backoff; see
/// [runPendingNotificationActions] for why the two are kept apart.
Future<bool> _runPendingActions({required bool retry}) async {
  DartPluginRegistrant.ensureInitialized();
  final stop = _actionsStop = _ActionsStop();
  try {
    final result = await stop.guard(drainPendingNotificationActions(
      shouldStop: () => stop.requested,
    ));
    if (result.done > 0) {
      debugPrint('[myemail] carried out ${result.done} from the shade');
      announceActionsDone();
    }
    // A summary left over by a pressed row, should the press isolate not
    // have caught it.
    await AndroidMailNotifier().dropEmptySummaries();
    if (retry) {
      // The whole queue, not only what this run listed when it began: a
      // press left over by a press job while this ran found this retry
      // already there, and would otherwise be left with nobody to look.
      final left = result.leftOver || (await PendingActions().waiting()).isNotEmpty;
      if (left) debugPrint('[myemail] notification presses still waiting');
      return !left;
    }
    if (!result.leftOver) return true;
    debugPrint('[myemail] notification presses left: ${result.waiting} '
        'waiting, ${result.held} held elsewhere');
    await scheduleNotificationActionsRetry();
    return true;
  } catch (e, stack) {
    debugPrint('[myemail] pending notification actions failed: $e');
    debugPrint('$stack');
    // Something is still in the queue, most likely. The retry job comes
    // back for it; a press job leaves one behind it.
    if (retry) return false;
    try {
      await scheduleNotificationActionsRetry();
    } catch (_) {}
    return true;
  } finally {
    if (identical(_actionsStop, stop)) _actionsStop = null;
  }
}

/// How long one of the steps a background pass takes after the mail may
/// hold it: the phone's calendar, the meeting reminders and Duet.
///
/// When the calendar calls had no limit of their own, one never answered
/// held the live worker's pass for good, and with it every pass after: no
/// mail was checked again until the app was opened. They have one now.
/// This is for whatever else may yet hang in a step, so that nothing after
/// the mail can hold the loop.
@visibleForTesting
const stepAfterMailWithin = Duration(minutes: 3);

/// [step], one of those, waited for no longer than [stepAfterMailWithin].
/// Past it the pass goes on without it. The step is not stopped: it ends,
/// or fails, by itself, and as each notes when it ran before it starts,
/// the passes soon after do not run a second one alongside it.
@visibleForTesting
Future<void> stepAfterMail(String what, Future<void> step) =>
    step.timeout(stepAfterMailWithin, onTimeout: () {
      debugPrint('[myemail] $what not done after '
          '${stepAfterMailWithin.inMinutes} minutes: the pass goes on '
          'without it');
    });

/// Meeting reminders, the morning's agenda and the calendar widget after
/// a pass: every quarter hour at most, and at once for each account whose
/// meeting mail the pass found ([BackgroundSyncReport.meetingMail]), its
/// calendar read again so they have a meeting moved or called off as its
/// mail arrives (calendar idea #74). Once read, the app, if it is open, is
/// told, for the calendar screens it shows. One of the steps after the
/// mail: see [stepAfterMail]. Never throws.
@visibleForTesting
Future<void> keepCalendarAfterPass(
  MailEngine engine,
  UiStateStore uiState,
  MailNotifier notifier,
  HomeScreenSurface surface,
  BackgroundSyncReport report, {
  InternetCalendars links = const NoInternetCalendars(),
  DateTime Function() clock = DateTime.now,
}) {
  Future<void> keepUp() async {
    await keepCalendarUpIfDue(
      engine,
      uiState,
      notifier,
      surface,
      links: links,
      meetingMail: report.meetingMail,
      clock: clock,
    );
    if (report.meetingMail.isNotEmpty) {
      announceCalendarReadAgain(report.meetingMail);
    }
  }

  return stepAfterMail('meeting reminders', keepUp());
}

/// After Duet's meetings were added to [accountId]'s calendar: it read
/// again, as for meeting mail, so the meeting's reminder is set and the
/// widget has it, and the app, if it is open, told, for the calendar
/// screens it shows. One of the steps after the mail. Never throws.
@visibleForTesting
Future<void> readCalendarAfterDuet(
  MailEngine engine,
  UiStateStore uiState,
  MailNotifier notifier,
  String accountId, {
  HomeScreenSurface? surface,
  InternetCalendars? links,
}) async {
  await keepCalendarUpIfDue(
    engine,
    uiState,
    notifier,
    surface ?? homeScreenSurface(),
    links: links ?? FileInternetCalendars(),
    meetingMail: {accountId},
  );
  announceCalendarReadAgain({accountId});
}

/// The foreground modes: one worker that stays alive and loops, for as long
/// as Android keeps its foreground service going.
///
/// Returns true either way. A false here would make WorkManager retry with
/// backoff, and a worker Android refused its service would be refused again.
Future<bool> _runLive(Map<String, dynamic>? inputData) async {
  DartPluginRegistrant.ensureInitialized();

  final mode = SyncMode.values.firstWhere(
    (m) => m.name == inputData?['mode'],
    orElse: () => SyncMode.frequent,
  );

  MailDatabase? database;
  CachedImapEngine? engine;
  try {
    final prefs = await SharedPreferencesWithCache.create(
      cacheOptions: const SharedPreferencesWithCacheOptions(),
    );
    database = MailDatabase.open();
    final liveEngine = CachedImapEngine(
      accountStore: PrefsAccountStore(prefs),
      credentialStore: SecureCredentialStore(),
      cache: DriftCacheStore(database),
      folderLists: PrefsFolderListStore(prefs),
      wellKnownFolders: PrefsWellKnownFolderStore(prefs),
      graphIdMap: DriftGraphIdMap(database),
      // Read again with the rest each pass: see prefs.reloadCache below.
      senderBlocks: () => SenderBlocks.fromJsonString(
        prefs.getString(UiStateKeys.senderBlocks),
      ),
      onChangesWaiting: _askForWaitingChanges,
    );
    engine = liveEngine;

    final state = PrefsSyncStateStore();
    final notifier = AndroidMailNotifier();
    final sync = BackgroundSync(
      engine: liveEngine,
      notifier: notifier,
      state: state,
      // As written by the app too, read again each pass: see
      // BackgroundSync.listedLately. Here and not in a one-off pass: this
      // engine's connections know where each folder is from the passes
      // before, and one built for a single pass would walk to find out.
      listedAt: liveEngine.folderLists.writtenAt,
      // From the settings as reloaded each pass: see prefs.reloadCache.
      inMeeting: (now) =>
          inMeetingFromKept(liveEngine, PrefsUiStateStore(prefs), now),
      // Replies to your meetings filed (#52), read the same way.
      replyFiling: () => replyFilingIn(PrefsUiStateStore(prefs)),
    );

    final widgets = MailboxWidgets(
      surface: homeScreenSurface(),
      store: PrefsWidgetStateStore(),
    );

    final stop = _liveStop = LiveWorkerStop();
    final plan = PushPassPlan();
    // When the last pass began: push's minute is counted from there, not
    // from its end, or a pass of twenty seconds made it eighty.
    var passStarted = DateTime.now();
    final outcome = await stop.guard(LiveSyncLoop(
      // The widgets are brought up to date after every pass rather than when
      // the worker finishes, because this worker runs for hours.
      onePass: () async {
        // The account list as it is now. This worker runs for most of an
        // hour, and read it once at the start: an account removed in the
        // app went on being synced and announced here, and one added was
        // not watched until the next worker.
        passStarted = DateTime.now();
        await prefs.reloadCache();
        await liveEngine.releaseRemovedAccounts();
        // Every minute the accounts that cannot say when mail arrives;
        // everything when one that can has spoken, and every five minutes.
        final full = mode != SyncMode.realtime || plan.nextIsFull();
        final report = full
            ? await sync.run()
            : await sync.run(
                only: (a) => !CachedImapEngine.hearsNewMail(a),
                listFolders: false,
              );
        announceBackgroundPassDone();
        // From what the pass has just written, not done over again; see
        // MailboxWidgets.refresh. After the minute check nothing at all is
        // asked: a widget on a folder it does not sync is brought up to
        // date by the next pass over everything, within five minutes.
        await widgets.refresh(
          liveEngine,
          fromCache: !full,
          synced: report.synced,
        );
        // At most every half hour, whatever the pass's own pace. This and
        // the two after it hold the pass for a few minutes at most: see
        // stepAfterMail.
        await stepAfterMail(
          'phone calendar',
          syncPhoneCalendarsIfDue(liveEngine, PrefsUiStateStore(prefs)),
        );
        // Meeting reminders, the morning's agenda and the calendar widget,
        // every quarter hour at most, and at once for meeting mail.
        await keepCalendarAfterPass(
          liveEngine,
          PrefsUiStateStore(prefs),
          notifier,
          homeScreenSurface(),
          report,
          links: FileInternetCalendars(),
        );
        // The Inboxes for Duet, at most every five minutes.
        await stepAfterMail(
          'duet upload',
          sendToDuetIfDue(
            liveEngine,
            PrefsUiStateStore(prefs),
            SecureCredentialStore(),
          ),
        );
        // The meetings Duet asked for, at most every five minutes.
        await stepAfterMail(
          'duet meetings',
          takeDuetMeetingsIfDue(
            liveEngine,
            PrefsUiStateStore(prefs),
            SecureCredentialStore(),
            notifier,
            afterAdding: (accountId) => readCalendarAfterDuet(
              liveEngine,
              PrefsUiStateStore(prefs),
              notifier,
              accountId,
            ),
          ),
        );
        await state.writeLastLivePass(DateTime.now());
        return report;
      },
      waitForNext: () async => plan.waited(
        spoke: await _waitForNext(mode, liveEngine, since: passStarted),
      ),
      stopSignal: stop.signal,
      stillForeground:
          foregroundCheck(const MyEmailPower().foregroundServiceRunning),
    ).run());
    debugPrint('[myemail] live worker finished: $outcome');

    // Refused its service: occasional checks until the app is opened, which
    // starts push again where Android allows it. See restartStalledLiveSync.
    final current = await state.readPrefs();
    if (fallsBack(outcome, current)) {
      await state.writeLiveRefused(DateTime.now());
      await _registerPeriodicPass(
        const Duration(minutes: SyncPrefs.minimumIntervalMinutes),
      );
      debugPrint('[myemail] live: Android refused the foreground service; '
          'checking every ${SyncPrefs.minimumIntervalMinutes} minutes '
          'until MyEmail is opened');
    }
    return true;
  } catch (e, stack) {
    debugPrint('[myemail] live worker threw: $e');
    debugPrint('$stack');
    // Still hand over, a minute on, while the settings ask for it. Ending
    // here used to leave push off with nothing to say so until the app was
    // next opened; the delay keeps a fault that repeats from spinning.
    try {
      final current = await PrefsSyncStateStore().readPrefs();
      if (current.mode.needsForegroundService) {
        await _startLiveWorker(current, after: const Duration(minutes: 1));
      }
    } catch (e) {
      debugPrint('[myemail] could not hand the live worker over: $e');
    }
    return true;
  } finally {
    await engine?.close();
    await database?.close();
  }
}

/// What the loop waits on between passes, per mode.
/// Whether a server said there was something new, rather than the wait
/// simply running out. Push's wait is counted from [since], when the pass
/// before it began.
Future<bool> _waitForNext(
  SyncMode mode,
  CachedImapEngine engine, {
  required DateTime since,
}) async {
  if (mode != SyncMode.realtime) {
    await Future<void>.delayed(frequentSyncInterval);
    return false;
  }
  // Push: hold an IDLE on every watched inbox and return the moment one of
  // them speaks. The renew interval caps it, because a server drops an IDLE
  // that is never re-issued and silence would look identical to no mail.
  //
  // The inboxes come from the folder lists the pass just saved, not from the
  // server. Asking the server again was redundant, and it threw for any
  // account that could not be reached in anything but a plain connection
  // failure — a revoked app password, a Microsoft sign-in to redo — which
  // ended the worker and every account's notifications with it.
  final inboxes = <String>[];
  final watched = <Account>[];
  for (final account in await engine.loadAccounts()) {
    for (final folder in await _foldersToWatch(engine, account.id)) {
      if (folder.role != FolderRole.inbox) continue;
      inboxes.add(folder.id);
      watched.add(account);
    }
  }
  return engine.awaitNewMail(
    inboxes,
    timeout: liveWaitLeft(liveWaitFor(watched), since: since),
  );
}

/// What is left of [wait], counted from [since], and never under ten
/// seconds: a pass that took longer than the wait is followed by a short
/// breath rather than straight by the next.
Duration liveWaitLeft(
  Duration wait, {
  required DateTime since,
  DateTime? now,
}) {
  final left = wait - (now ?? DateTime.now()).difference(since);
  const least = Duration(seconds: 10);
  return left < least ? least : left;
}

/// How long the push worker waits for news before looking anyway.
///
/// The IDLE renewal, unless a watched account cannot IDLE. Microsoft's
/// mail comes over Graph, where waiting is a plain sleep, so its new mail
/// was found only when Gmail spoke or the renewal came round: up to 24
/// minutes. With one watched, the wait is [pushPollInterval], a minute.
Duration liveWaitFor(Iterable<Account> watched) =>
    watched.every(CachedImapEngine.hearsNewMail)
        ? idleRenewInterval
        : pushPollInterval;

/// The account's folders as last saved, asking the server only when nothing
/// has been saved yet, and never letting one account's trouble out.
Future<List<MailFolder>> _foldersToWatch(
  CachedImapEngine engine,
  String accountId,
) async {
  try {
    final saved = await engine.cachedFolders(accountId);
    return saved.isNotEmpty ? saved : await engine.loadFolders(accountId);
  } catch (e) {
    debugPrint('[myemail] not watching $accountId: $e');
    return const [];
  }
}

Future<bool> _runOnePass() async {
  // Nothing is registered in a fresh isolate, so secure storage, sqlite and
  // the notification channel are all unavailable until this runs.
  DartPluginRegistrant.ensureInitialized();

  MailDatabase? database;
  CachedImapEngine? engine;
  try {
    final prefs = await SharedPreferencesWithCache.create(
      cacheOptions: const SharedPreferencesWithCacheOptions(),
    );
    database = MailDatabase.open();
    engine = CachedImapEngine(
      accountStore: PrefsAccountStore(prefs),
      credentialStore: SecureCredentialStore(),
      cache: DriftCacheStore(database),
      folderLists: PrefsFolderListStore(prefs),
      wellKnownFolders: PrefsWellKnownFolderStore(prefs),
      graphIdMap: DriftGraphIdMap(database),
      senderBlocks: () => SenderBlocks.fromJsonString(
        prefs.getString(UiStateKeys.senderBlocks),
      ),
      onChangesWaiting: _askForWaitingChanges,
    );

    final notifier = AndroidMailNotifier();
    final passEngine = engine;
    final report = await BackgroundSync(
      engine: passEngine,
      notifier: notifier,
      state: PrefsSyncStateStore(),
      inMeeting: (now) =>
          inMeetingFromKept(passEngine, PrefsUiStateStore(prefs), now),
      replyFiling: () => replyFilingIn(PrefsUiStateStore(prefs)),
    ).run();
    announceBackgroundPassDone();

    // After the sync, so the numbers it writes are the ones just fetched,
    // and from them rather than fetched again. It never throws; see
    // MailboxWidgets.refresh.
    await MailboxWidgets(
      surface: homeScreenSurface(),
      store: PrefsWidgetStateStore(),
    ).refresh(engine, synced: report.synced);
    // Never throws, and does nothing where no calendar is shown there. As
    // in the live worker, this and the two after it hold the pass for a
    // few minutes at most: see stepAfterMail.
    await stepAfterMail(
      'phone calendar',
      syncPhoneCalendarsIfDue(engine, PrefsUiStateStore(prefs)),
    );
    // Meeting reminders, the morning's agenda and the calendar widget, at
    // once for meeting mail. Never throws either.
    await keepCalendarAfterPass(
      engine,
      PrefsUiStateStore(prefs),
      notifier,
      homeScreenSurface(),
      report,
      links: FileInternetCalendars(),
    );
    // Nor this, where nothing is sent to Duet.
    await stepAfterMail(
      'duet upload',
      sendToDuetIfDue(
        engine,
        PrefsUiStateStore(prefs),
        SecureCredentialStore(),
      ),
    );
    // Nor this, where Duet may add no meetings.
    await stepAfterMail(
      'duet meetings',
      takeDuetMeetingsIfDue(
        engine,
        PrefsUiStateStore(prefs),
        SecureCredentialStore(),
        notifier,
        afterAdding: (accountId) => readCalendarAfterDuet(
          passEngine,
          PrefsUiStateStore(prefs),
          notifier,
          accountId,
        ),
      ),
    );

    debugPrint('[myemail] background pass: $report');
    for (final failure in report.failures) {
      debugPrint('[myemail] background pass failure: $failure');
    }

    // Returning false asks WorkManager to retry with backoff: see
    // BackgroundSyncReport.worthRetrying for why that is so rarely right.
    return !report.worthRetrying;
  } catch (e, stack) {
    debugPrint('[myemail] background pass threw: $e\n$stack');
    return false;
  } finally {
    // The isolate is about to be torn down either way, but an IMAP socket and
    // a SQLite handle left open are the two things that survive long enough to
    // matter to the next pass.
    await engine?.close();
    await database?.close();
  }
}

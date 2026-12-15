import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/duet/duet_meetings.dart';
import '../data/duet/duet_uploader.dart';
import '../data/ui_state_store.dart';
import '../domain/duet_settings.dart';
import 'providers.dart';
import 'sync_providers.dart' show mailNotifierProvider;

/// Settings, Claude (Duet), kept where the background worker reads them.
class DuetSettingsNotifier extends Notifier<DuetSettings> {
  late UiStateStore _store;

  @override
  DuetSettings build() {
    final store = _store = ref.watch(uiStateStoreProvider);
    listenSelf((_, next) => store.writeString(UiStateKeys.duet, next.toJson()));
    return DuetSettings.fromJson(store.readString(UiStateKeys.duet));
  }

  void setEnabled(bool on) => state = state.copyWith(enabled: on);

  /// The connector's address set to [server], where it is one
  /// ([DuetSettings.addressOf]), and kept where the background reads it
  /// before this returns, so a pass that starts at once goes there. Only
  /// as the Duet screen keeps the field (Done, Send now, Back, the app
  /// leaving the front), never as it is typed: a pass sent the key and the
  /// mail to a host half typed.
  Future<void> setServer(String server) async {
    final address = DuetSettings.addressOf(server);
    if (address == null) return;
    state = state.copyWith(server: address);
    await _store.writeString(UiStateKeys.duet, state.toJson());
  }

  /// [accountId] sent or not; ticked the first time, Hadco's address starts
  /// read-once.
  void setSent(String accountId, bool sent, {required String address}) {
    final accounts = {...state.accounts};
    final readOnce = {...state.readOnce};
    if (sent) {
      if (accounts.add(accountId) && DuetSettings.readOnceByDefault(address)) {
        readOnce.add(accountId);
      }
    } else {
      accounts.remove(accountId);
      readOnce.remove(accountId);
    }
    state = state.copyWith(accounts: accounts, readOnce: readOnce);
  }

  void setReadOnce(String accountId, bool once) => state = state.copyWith(
        readOnce: once
            ? {...state.readOnce, accountId}
            : ({...state.readOnce}..remove(accountId)),
      );

  /// The account whose calendar Duet may add meetings to, or null for
  /// none.
  void setMeetingsAccount(String? accountId) =>
      state = state.copyWith(meetingsAccountId: accountId);

  /// [accountIds] removed from the app: no longer sent, so the next pass
  /// clears them from the connector. Left ticked, Settings went on counting
  /// them, and the Duet screen, which lists only the accounts there now,
  /// could not untick them. One that took Duet's meetings takes none now.
  void forget(Set<String> accountIds) {
    final meetings = state.meetingsAccountId;
    final meetingsGone = meetings != null && accountIds.contains(meetings);
    if (!accountIds.any(state.accounts.contains) &&
        !accountIds.any(state.readOnce.contains) &&
        !meetingsGone) {
      return;
    }
    state = state.copyWith(
      accounts: state.accounts.difference(accountIds),
      readOnce: state.readOnce.difference(accountIds),
      meetingsAccountId: meetingsGone ? null : meetings,
    );
  }
}

final duetSettingsProvider =
    NotifierProvider<DuetSettingsNotifier, DuetSettings>(DuetSettingsNotifier.new);

/// The uploader, with the app's engine and stores; a test's own client in
/// tests.
final duetUploaderProvider = Provider<DuetUploader>((ref) => DuetUploader(
      engine: ref.watch(mailEngineProvider),
      ui: ref.watch(uiStateStoreProvider),
      secrets: ref.watch(credentialStoreProvider),
    ));

/// Duet's meetings as Send now takes them, with the app's engine, stores
/// and notices; a test's own client in tests.
final duetMeetingsProvider = Provider<DuetMeetings>((ref) => DuetMeetings(
      engine: ref.watch(mailEngineProvider),
      ui: ref.watch(uiStateStoreProvider),
      secrets: ref.watch(credentialStoreProvider),
      notifier: ref.watch(mailNotifierProvider),
    ));

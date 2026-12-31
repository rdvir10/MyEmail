import 'dart:async';

import 'package:myemail/data/mail_engine.dart';

/// A [ContactSyncService] for the screen and the shell: a status set by the
/// test, the accounts' access, and a record of every call.
///
/// [startIfDue] keeps the runner's own rule, so a test can show the shell's
/// part in it: a run when the first sync was started and the last completed
/// one is [ContactSyncStatus.dueAfter] old by [now], or the first sync is
/// unfinished.
class FakeContactSync implements ContactSyncService {
  FakeContactSync({
    ContactSyncStatus status = const ContactSyncStatus(),
    Map<String, ContactSyncAccess>? access,
    this.previewAnswer = const ContactSyncPreview(),
    this.backupFiles = const [],
  })  : current = status,
        accessFor = access ?? {};

  /// What [status] answers; [set] changes it.
  ContactSyncStatus current;

  /// Each account's access, by id; unknown ones are allowed.
  final Map<String, ContactSyncAccess> accessFor;

  ContactSyncPreview previewAnswer;
  Object? previewFailure;

  /// What [choose] throws, as the runner refuses a pair while a run is
  /// going or for an account that cannot sync.
  Object? chooseFailure;

  /// What [answerQuestion] throws, as the runner refuses an answer to a
  /// question that has changed since it was drawn.
  Object? answerFailure;

  /// What [backup] throws, as when an address book cannot be read.
  Object? backupFailure;

  /// Holds [backup] until completed, as reading an address book takes.
  Completer<void>? backupGate;

  /// What [mergeCopies] throws, as when the runner cannot be reached.
  Object? mergeFailure;

  /// What [mergeCopies] does to the status, as the runner asks for a
  /// merge; nothing when null, as with nothing to merge.
  void Function()? onMergeCopies;

  /// What [answerCopies] and [answerAllCopies] throw, as the runner
  /// refuses an answer for a person no longer listed as shown.
  Object? copiesFailure;
  List<ContactSyncBackupFile> backupFiles;

  /// The clock [startIfDue] judges by.
  DateTime now = DateTime.now();

  final _changes = StreamController<void>.broadcast();

  /// Every call, by name, in order.
  final List<String> calls = [];
  final List<({String google, String graph})> chosen = [];
  final List<(ContactSyncQuestionKind, ContactSyncChoice)> questionAnswers =
      [];

  /// The items each answer to a question named, in step with
  /// [questionAnswers]: null for the whole question.
  final List<Set<String>?> questionItems = [];
  final List<({int id, ContactSyncChoice choice, String? candidateId})>
      lookAnswers = [];

  /// Needs a look items [answerLook] finds gone, as a run takes one away
  /// meanwhile: it answers nothing, and says so.
  final Set<int> lookGone = {};

  /// Each [answerAllDiffering] call: the answer, and the items shown, id
  /// to version.
  final List<({ContactSyncChoice choice, Map<int, String> looks})>
      allDiffering = [];

  /// What [answerAllDiffering] throws, as the runner refuses an answer
  /// when none of the items shown is still as it was shown.
  Object? allDifferingFailure;

  /// The items [answerAllDiffering] says it answered, as the runner skips
  /// those gone or changed since they were shown; null: all it was given.
  Set<int>? allDifferingAnswered;
  final List<int> restored = [];

  /// Each [answerCopies] call: the person, the copy kept (null: leave
  /// them), and the version shown.
  final List<({String person, String? keep, String version})> copiesAnswers =
      [];

  /// Each [answerAllCopies] call: the people shown, key to version.
  final List<Map<String, String>> allCopiesAnswers = [];

  /// Each [backup] call's side asked for alone (null: both).
  final List<ContactSide?> backupsOf = [];
  final List<DateTime> noticesSeen = [];
  final List<String> accessAsked = [];

  /// Runs [startIfDue] started.
  int runs = 0;

  /// How many times [status] was read.
  int statusReads = 0;

  /// Holds [start] until completed, as a first sync takes its time.
  Completer<void>? startGate;

  int count(String call) => calls.where((c) => c == call).length;

  /// A new status, as the runner would say one.
  void set(ContactSyncStatus status) {
    current = status;
    _changes.add(null);
  }

  /// What [status] throws, as when this device's record cannot be read.
  Object? statusFailure;

  @override
  Future<ContactSyncStatus> status() async {
    statusReads++;
    if (statusFailure case final failure?) throw failure;
    return current;
  }

  @override
  Stream<void> get changed => _changes.stream;

  @override
  Future<ContactSyncAccess> access(String accountId) async {
    accessAsked.add(accountId);
    return accessFor[accountId] ??
        const ContactSyncAccess(ContactSyncAccessState.allowed);
  }

  @override
  Future<void> choose({
    required String googleAccountId,
    required String graphAccountId,
  }) async {
    calls.add('choose');
    if (chooseFailure case final failure?) throw failure;
    chosen.add((google: googleAccountId, graph: graphAccountId));
    set(copy(current, google: googleAccountId, graph: graphAccountId));
  }

  @override
  Future<ContactSyncPreview> preview() async {
    calls.add('preview');
    if (previewFailure case final failure?) throw failure;
    return previewAnswer;
  }

  @override
  Future<List<ContactSyncBackupFile>> backup({ContactSide? only}) async {
    calls.add('backup');
    backupsOf.add(only);
    await backupGate?.future;
    if (backupFailure case final failure?) throw failure;
    return [
      for (final f in backupFiles)
        if (only == null || f.side == only) f,
    ];
  }

  @override
  Future<void> start() async {
    calls.add('start');
    await startGate?.future;
  }

  @override
  Future<void> syncNow() async => calls.add('syncNow');

  @override
  Future<bool> startIfDue() async {
    calls.add('startIfDue');
    final s = current;
    final last = s.lastDoneAt;
    final due = s.firstStarted &&
        (s.firstUnfinished ||
            last == null ||
            now.difference(last) >= ContactSyncStatus.dueAfter);
    if (!due) return false;
    runs++;
    set(copy(s, lastDoneAt: now));
    return true;
  }

  @override
  Future<void> stop() async => calls.add('stop');

  @override
  Future<void> answerQuestion(
    ContactSyncQuestionKind kind,
    ContactSyncChoice choice, {
    Set<String>? items,
  }) async {
    calls.add('answerQuestion');
    if (answerFailure case final failure?) throw failure;
    questionAnswers.add((kind, choice));
    questionItems.add(items);
  }

  @override
  Future<bool> answerLook(
    int lookId,
    ContactSyncChoice choice, {
    String? candidateId,
  }) async {
    calls.add('answerLook');
    lookAnswers.add((id: lookId, choice: choice, candidateId: candidateId));
    return !lookGone.contains(lookId);
  }

  @override
  Future<Set<int>> answerAllDiffering(
    ContactSyncChoice choice,
    Map<int, String> looks,
  ) async {
    calls.add('answerAllDiffering');
    if (allDifferingFailure case final failure?) throw failure;
    allDiffering.add((choice: choice, looks: looks));
    return allDifferingAnswered ?? looks.keys.toSet();
  }

  /// Each [mergeLooks] call.
  final List<Map<int, ContactMergeAsk>> merges = [];

  /// What [mergeLooks] throws, as [allDifferingFailure].
  Object? mergeLooksFailure;

  /// The items [mergeLooks] says it took; null: all it was given.
  Set<int>? mergeLooksTakes;

  @override
  Future<Set<int>> mergeLooks(Map<int, ContactMergeAsk> looks) async {
    calls.add('mergeLooks');
    if (mergeLooksFailure case final failure?) throw failure;
    merges.add(looks);
    return mergeLooksTakes ?? looks.keys.toSet();
  }

  /// Each [answerMatches] call.
  final List<Map<int, ContactMatchAsk>> matched = [];

  /// What [answerMatches] throws, as [allDifferingFailure].
  Object? answerMatchesFailure;

  /// The items [answerMatches] says it took; null: all it was given.
  Set<int>? answerMatchesTakes;

  @override
  Future<Set<int>> answerMatches(Map<int, ContactMatchAsk> looks) async {
    calls.add('answerMatches');
    if (answerMatchesFailure case final failure?) throw failure;
    matched.add(looks);
    return answerMatchesTakes ?? looks.keys.toSet();
  }

  @override
  Future<void> restore(int deletedId) async {
    calls.add('restore');
    restored.add(deletedId);
  }

  @override
  Future<void> syncHere() async => calls.add('syncHere');

  @override
  Future<void> mergeCopies() async {
    calls.add('mergeCopies');
    if (mergeFailure case final failure?) throw failure;
    onMergeCopies?.call();
  }

  @override
  Future<void> answerCopies(String person, String? keep, String version) async {
    calls.add('answerCopies');
    if (copiesFailure case final failure?) throw failure;
    copiesAnswers.add((person: person, keep: keep, version: version));
  }

  @override
  Future<void> answerAllCopies(Map<String, String> people) async {
    calls.add('answerAllCopies');
    if (copiesFailure case final failure?) throw failure;
    allCopiesAnswers.add(people);
  }

  @override
  Future<void> noticeSeen(DateTime at) async {
    calls.add('noticeSeen');
    noticesSeen.add(at);
    if (current.notice?.at == at) set(copy(current, dropNotice: true));
  }

  /// [s] with the accounts, the last completed run or the notice changed.
  static ContactSyncStatus copy(
    ContactSyncStatus s, {
    String? google,
    String? graph,
    DateTime? lastDoneAt,
    bool dropNotice = false,
  }) =>
      ContactSyncStatus(
        googleAccountId: google ?? s.googleAccountId,
        graphAccountId: graph ?? s.graphAccountId,
        firstStartedAt: s.firstStartedAt,
        firstDoneAt: s.firstDoneAt,
        lastAttemptAt: s.lastAttemptAt,
        lastDoneAt: lastDoneAt ?? s.lastDoneAt,
        running: s.running,
        last: s.last,
        halt: s.halt,
        questions: s.questions,
        needsALook: s.needsALook,
        recentlyDeleted: s.recentlyDeleted,
        googleCount: s.googleCount,
        graphCount: s.graphCount,
        notice: dropNotice ? null : s.notice,
        duplicates: s.duplicates,
        copies: s.copies,
      );
}

part of 'managed_app_data.dart';

enum ManagedStartupReadiness { ready, aiUnavailable, dailyUnavailable }

enum ManagedInstallationOrigin { existing, verifiedFresh, undetermined }

enum ManagedDailyFileState { missing, empty, records, invalid }

/// A failed startup must never be interpreted as permission to use legacy I/O.
/// When data is absent, the path or write ownership could not be established.
final class ManagedStartupResult {
  const ManagedStartupResult({
    required this.readiness,
    this.data,
    this.origin = ManagedInstallationOrigin.undetermined,
    this.dailyState = ManagedDailyFileState.invalid,
    this.historyBefore,
    this.historyAfter,
    this.inputEvidence,
  });

  final ManagedStartupReadiness readiness;
  final ManagedAppData? data;
  final ManagedInstallationOrigin origin;
  final ManagedDailyFileState dailyState;
  final AiHistoryInspection? historyBefore;
  final AiHistoryInspection? historyAfter;
  final AiInputEvidenceStatus? inputEvidence;
}

Future<Directory> _checkTemporaryArea(Directory directory) async {
  final root = await Directory.systemTemp.resolveSymbolicLinks();
  final area = DataFileBoundary(directory).checkDirectory(directory.path);
  if (!p.isWithin(root, area.path)) {
    throw ArgumentError('An isolated temporary directory is required');
  }
  if (await area
      .list(recursive: true, followLinks: false)
      .any((entry) => entry is Link)) {
    throw ArgumentError('Linked entries are not allowed in the test area');
  }
  return area;
}

Future<ManagedStartupResult> _openProductionArea() async {
  if (RootIsolateToken.instance == null) {
    return const ManagedStartupResult(
      readiness: ManagedStartupReadiness.dailyUnavailable,
    );
  }
  final Directory area;
  try {
    final directory = await getApplicationDocumentsDirectory();
    area = DataFileBoundary(directory).checkDirectory(directory.path);
    LegacyDataBoundary.claimCanonicalArea(area.path);
  } catch (_) {
    return const ManagedStartupResult(
      readiness: ManagedStartupReadiness.dailyUnavailable,
    );
  }

  AiHistoryMarkerStore markers = const _UnavailableStartupMarkers();
  AiConsentService? consent;
  var noPriorSettings = false;
  try {
    final settings = await SharedPreferences.getInstance();
    noPriorSettings = settings.getKeys().isEmpty;
    markers = PreferencesAiHistoryMarkerStore(settings);
    consent = AiConsentService(PreferencesAiConsentStore(settings));
  } catch (_) {
    // Settings failure withholds AI access while allowing independent daily I/O.
  }
  return _startManagedArea(
    area,
    markers,
    consent,
    DateTime.now,
    platformAccess: ManagedPlatformAccess.production,
    allowFirstDayArming: noPriorSettings,
    generationPro: () => PurchaseService.I.isProEffective,
    localName: UserPrefs.getDisplayName,
    // H3 release prerequisites are pending. Only isolated startup can supply
    // a transport until generation is approved for normal use.
  );
}

Future<ManagedStartupResult> _startManagedArea(
  Directory area,
  AiHistoryMarkerStore markers,
  AiConsentService? consent,
  DateTime Function() now, {
  required ManagedPlatformAccess platformAccess,
  bool verifiedFreshInstallation = false,
  bool allowFirstDayArming = true,
  bool Function()? generationPro,
  Future<String?> Function()? localName,
  http.Client Function()? generationClient,
}) async {
  final boundary = DataFileBoundary(area);
  final List<String> names;
  try {
    names =
        await area
            .list(followLinks: false)
            .map((entry) => p.basename(entry.path).toLowerCase())
            .toList();
  } on FileSystemException {
    return const ManagedStartupResult(
      readiness: ManagedStartupReadiness.dailyUnavailable,
    );
  }

  AiHistoryInspection? before;
  try {
    before = await AiHistoryStore(
      area,
    ).inspectState(marker: await markers.read());
  } on Exception {
    // An unreadable independent witness cannot authorize a new history.
  } on StateError {
    // The platform settings store may be unavailable.
  }

  final managedEvidence = names.any(
    (name) =>
        name == AiHistoryStore.stateFile ||
        name == AiHistoryStore.pendingFile ||
        name == DailyAiDeletionService.intentFile ||
        name == DailyAiDeletionService.markerFile ||
        name.startsWith('ai_comment_log_input_evidence') ||
        name.startsWith('ai_history_recovery_'),
  );
  final fresh =
      verifiedFreshInstallation &&
      names.isEmpty &&
      before?.status == AiHistoryStatus.newUser;
  final canArmFirstDay =
      allowFirstDayArming &&
      !verifiedFreshInstallation &&
      names.isEmpty &&
      before?.status == AiHistoryStatus.newUser;
  final existing =
      before?.status == AiHistoryStatus.legacy ||
      before?.status == AiHistoryStatus.managed ||
      before?.main == AiHistorySourceStatus.valid ||
      before?.backup == AiHistorySourceStatus.valid ||
      before?.previousBackup == AiHistorySourceStatus.valid ||
      names.contains(DailyAiDeletionService.dailyFile.toLowerCase()) ||
      names.contains(ReflectionRepository.favoriteFile) ||
      names.any(DailyAiDeletionService.isDailyRecoveryEntry);
  final origin =
      fresh
          ? ManagedInstallationOrigin.verifiedFresh
          : existing
          ? ManagedInstallationOrigin.existing
          : ManagedInstallationOrigin.undetermined;

  final data = ManagedAppData._(
    AiHistoryStore(
      area,
      generationClock: now,
      verifiedFreshInstallation: fresh,
      allowFirstDayArming: canArmFirstDay,
      allowGeneratedWrites: false,
    ),
    markers,
    (_) async => const AiHistoryDraftNotEligible(),
    now,
    generationPro ?? () => false,
    () async => throw UnsupportedError('Production import is not connected'),
    (_) async => throw UnsupportedError('Production export is not connected'),
    consent,
    platformAccess,
    null,
    protectMissingDailyWithRecovery: true,
    generateFromDaily:
        generationPro == null || generationClient == null
            ? null
            : (key, bytes, period) => AiCommentService.generateFromManagedRows(
              key,
              ManagedAppData.decodeDaily(bytes),
              period: period,
              now: now(),
              localName: localName ?? () async => null,
              clientFactory: generationClient,
            ),
  );

  try {
    if (!await data.writer.claimStartupOwner()) {
      return const ManagedStartupResult(
        readiness: ManagedStartupReadiness.dailyUnavailable,
      );
    }
  } on Exception {
    return const ManagedStartupResult(
      readiness: ManagedStartupReadiness.dailyUnavailable,
    );
  } on StateError {
    return const ManagedStartupResult(
      readiness: ManagedStartupReadiness.dailyUnavailable,
    );
  }

  var dailyState = ManagedDailyFileState.invalid;
  var readiness = ManagedStartupReadiness.dailyUnavailable;
  AiHistorySnapshot? after;
  AiInputEvidenceStatus? inputEvidence;
  try {
    final file = boundary.file(DailyAiDeletionService.dailyFile);
    if (await file.exists()) {
      final version = await data.daily.readDailyVersion();
      if (version != null) {
        dailyState =
            ManagedAppData.decodeDaily(version.bytes).length == 1
                ? ManagedDailyFileState.empty
                : ManagedDailyFileState.records;
      }
    } else {
      dailyState = ManagedDailyFileState.missing;
    }

    if (dailyState != ManagedDailyFileState.invalid &&
        (dailyState != ManagedDailyFileState.missing ||
            !names.any(DailyAiDeletionService.isDailyRecoveryEntry))) {
      final deletion = await data.daily.reconcileAfterRestart(recoverAi: false);
      if (deletion.daily != DailyDeletionStatus.unknown) {
        readiness = ManagedStartupReadiness.aiUnavailable;
        await consent?.initialize();
        final missingManagedState =
            managedEvidence &&
            (before?.status == AiHistoryStatus.newUser ||
                before?.status == AiHistoryStatus.legacy);
        if (consent != null && before != null && !missingManagedState) {
          final status = await data.generation.start();
          after = await data.store.readSnapshot(marker: await markers.read());
          inputEvidence = await after.inspectInputEvidence(data.store);
          // Recovery can complete the AI side of a linked deletion.
          final observed = await data.daily.inspectPendingDeletion();
          if (observed.daily == DailyDeletionStatus.unknown) {
            readiness = ManagedStartupReadiness.dailyUnavailable;
          } else if (status == AiHistoryCommitStatus.committed &&
              after.inspection.status == AiHistoryStatus.managed &&
              !after.generationBoundaryBlocked &&
              consent.snapshot.availability !=
                  AiConsentAvailability.unverified &&
              inputEvidence != AiInputEvidenceStatus.unverified &&
              observed.ai != LinkedAiDeletionStatus.unknown) {
            readiness = ManagedStartupReadiness.ready;
            if (canArmFirstDay && consent.snapshot.record == null) {
              await data.daily.armFirstDayInput();
            }
          }
        }
      }
    }
  } on Exception {
    // Preserve the last verified readiness without trying legacy I/O.
  } on ArgumentError {
    // Path validation failure stays within the managed scope.
  } on StateError {
    // An unavailable owner or uncertain recovery never permits legacy I/O.
  }

  data._startup = Future.value(readiness == ManagedStartupReadiness.ready);
  return ManagedStartupResult(
    readiness: readiness,
    data: data,
    origin: origin,
    dailyState: dailyState,
    historyBefore: before,
    historyAfter: after?.inspection,
    inputEvidence: inputEvidence,
  );
}

class _UnavailableStartupMarkers implements AiHistoryMarkerStore {
  const _UnavailableStartupMarkers();

  @override
  Future<AiHistoryMarker?> read() async =>
      throw StateError('History settings unavailable');

  @override
  Future<void> write(AiHistoryMarker marker) async =>
      throw StateError('History settings unavailable');
}

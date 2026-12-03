/// Config controller using GetX for state management.
/// Manages loading, filtering, testing, and ranking of VPN configs.
library;

import 'dart:async';

import 'package:get/get.dart';
import 'package:logger/logger.dart';
import '../models/config.dart';
import '../models/config_source.dart';
import '../models/test_result.dart';
import '../services/config_service.dart';
import '../services/github_service.dart';
import 'connection_controller.dart';
import '../services/tester_service.dart';
import '../services/debug_service.dart';

class ConfigController extends GetxController {
  final ConfigService configService;
  final GitHubService githubService;
  final TesterService testerService;
  final Logger _log;

  // Observable state
  final RxList<Config> allConfigs = RxList<Config>();

  /// Hash → sourceId for every stored config. Lets [visibleConfigs] hide
  /// configs whose source is disabled without touching stored records.
  final RxMap<String, String> sourceIdByHash = RxMap<String, String>();

  /// hash -> every source that supplied it. A config stays visible while ANY
  /// of its sources is enabled; the single-id map remains for display.
  final RxMap<String, Set<String>> sourceIdsByHash = <String, Set<String>>{}.obs;

  /// hash → savedAt, for the "recently added" ordering.
  final RxMap<String, DateTime> savedAtByHash = <String, DateTime>{}.obs;

  /// Configs currently being single-tested (hashes), for progress states.
  final RxSet<String> testingHashes = RxSet<String>();
  final RxList<ConfigSource> sources = RxList<ConfigSource>();
  final RxMap<String, TestResult> testResults = RxMap<String, TestResult>();
  final RxList<ConfigRanking> rankings = RxList<ConfigRanking>();

  final RxBool isLoading = RxBool(false);

  /// Network refresh / testing in flight. Kept apart from [isLoading] on
  /// purpose: the library used to show a full-screen "Loading repositories &
  /// configs..." spinner whenever ANY network work ran — including the startup
  /// refresh and the reachability tests — so opening the Library mid-startup
  /// hid the whole stored list behind a spinner for minutes. The list should
  /// render stored configs immediately; refresh progress is a banner.
  final RxBool isRefreshing = RxBool(false);
  final RxString refreshStatus = RxString('');

  /// Refcount under [isRefreshing]: several sources fetch concurrently and
  /// each one would otherwise clear the flag the moment it finishes.
  int _refreshCount = 0;

  void _refreshBegin([String? status]) {
    _refreshCount++;
    isRefreshing.value = true;
    if (status != null) refreshStatus.value = status;
  }

  void _refreshEnd() {
    _refreshCount = (_refreshCount - 1).clamp(0, 1 << 30);
    if (_refreshCount == 0) {
      isRefreshing.value = false;
      refreshStatus.value = '';
    }
  }
  final RxString filterProtocol = RxString('all');
  final RxString filterSource = RxString('all');
  final RxString searchQuery = RxString('');
  final RxString sortBy = RxString('speed'); // speed, name, recently_added

  /// How many rows the library renders at a time.
  ///
  /// A real source returns thousands of configs. `ListView.builder` is lazy, but
  /// the *list* it is handed still had to be produced in full, and the screen
  /// rebuilt it on every Obx tick — including a full sort. The library now
  /// renders a window and grows it on demand.
  static const int configPageSize = 50;
  final RxInt visibleConfigLimit = RxInt(configPageSize);

  /// Shared revision for measurements and visibility, independent of dates.
  int _measurementEpoch = 0;
  int _resultEpoch = 0;
  int _savedAtEpoch = 0;
  (String, String, String, String, int, int)? _filteredCacheKey;
  List<Config> _filteredCache = const [];

  int _visibilityEpoch = 0;
  List<(String, String, bool)> _sourceVisibilityInputs = const [];
  int _cachedVisibilityEpoch = -1;
  List<Config> _visibleCache = const [];
  int _cachedSearchEpoch = -1;
  Map<String, String> _searchTextByHash = const {};
  int _cachedStatsEpoch = -1;
  Map<String, dynamic> _statsCache = const {};
  int _cachedBenchmarkEpoch = -1;
  List<Config> _benchmarkCache = const [];
  int _cachedFastestEpoch = -1;
  Config? _fastestCache;

  void _invalidateMeasurementCaches() => _measurementEpoch++;
  void _invalidateResults() {
    _resultEpoch++;
    _invalidateMeasurementCaches();
  }

  void _invalidateSavedAt() => _savedAtEpoch++;

  void _invalidateVisibility() {
    _visibilityEpoch++;
    // Drop old display text immediately on ownership or library changes.
    _searchTextByHash = const {};
    _cachedSearchEpoch = -1;
    _fastestCache = null;
    _benchmarkCache = const [];
    _cachedFastestEpoch = -1;
    _cachedBenchmarkEpoch = -1;
    _invalidateMeasurementCaches();
  }

  List<(String, String, bool)> _captureSourceVisibilityInputs() =>
      [for (final source in sources) (source.id, source.name, source.isEnabled)];

  void _onSourcesChanged() {
    // Refresh status, error, count and timestamps are UI metadata only.
    // Compare the ordered input projection (including duplicate IDs) rather
    // than a hash, so no collision can hide an ownership-policy change.
    final next = _captureSourceVisibilityInputs();
    final prior = _sourceVisibilityInputs;
    if (next.length == prior.length) {
      var same = true;
      for (var i = 0; i < next.length; i++) {
        if (next[i] != prior[i]) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    _sourceVisibilityInputs = next;
    _invalidateVisibility();
  }

  Future<void>? _initFuture;
  Future<void>? _emptyRefreshFuture;

  /// Single-flight initial hydration; callers must not auto-connect or fetch
  /// sources until the persisted ownership and source preferences are loaded.
  Future<void> initialize() => _initFuture ??= _initializeLibrary();

  Future<void> refreshEmptyLibraryOnce() =>
      _emptyRefreshFuture ??= _refreshEmptyLibrary();

  Future<void> _refreshEmptyLibrary() async {
    await initialize();
    if (_closed || configService.isVaultLocked || allConfigs.isNotEmpty) return;
    await fetchFromAllSources();
  }

  final Map<String, TestResult> _pendingPersist = {};
  final List<Worker> _filterWorkers = [];
  Timer? _persistTimer;
  Future<bool>? _persistInFlight;
  int _persistFailures = 0;
  bool _closed = false;

  /// Update only changed rows; publish one reactive event per result batch.
  /// Hydration uses testResults directly because loaded rows are already saved.
  void recordTestResults(Iterable<TestResult> results) {
    if (_closed) return;
    final changed = {for (final result in results) result.configHash: result};
    if (changed.isEmpty) return;
    _pendingPersist.addAll(changed);
    testResults.addAll(changed);
    _invalidateResults();
    _scheduleResultPersist();
  }

  void _scheduleResultPersist() {
    if (_closed || _persistTimer != null || _persistInFlight != null) return;
    // Fixed coalescing window: sustained updates cannot postpone indefinitely.
    // Avoid a tight disk-retry loop if the vault becomes unavailable.
    final delay = Duration(milliseconds: 750 * (1 << _persistFailures));
    _persistTimer = Timer(delay, () {
      _persistTimer = null;
      unawaited(flushTestResults());
    });
  }

  /// Drain currently queued rows, retaining failed writes for another attempt.
  Future<bool> flushTestResults() async {
    _persistTimer?.cancel();
    _persistTimer = null;
    final active = _persistInFlight;
    if (active != null && !await active) return false;
    while (_pendingPersist.isNotEmpty) {
      // Another drain may have started while this one awaited.
      final inFlight = _persistInFlight;
      if (inFlight != null) {
        if (!await inFlight) return false;
        continue;
      }
      final batch = Map<String, TestResult>.of(_pendingPersist);
      _pendingPersist.clear();
      final pending = _writeResultBatch(batch);
      _persistInFlight = pending;
      if (!await pending) return false;
    }
    return true;
  }

  Future<bool> _writeResultBatch(Map<String, TestResult> batch) async {
    var saved = false;
    try {
      saved = await configService.saveLibraryTestResults(batch.values);
    } catch (_) {
      _log.e('Error saving test result batch');
    } finally {
      if (saved) {
        _persistFailures = 0;
      } else {
        if (_persistFailures < 5) _persistFailures++;
        // Never overwrite a newer update or resurrect a removed result.
        for (final entry in batch.entries) {
          if (identical(testResults[entry.key], entry.value)) {
            _pendingPersist.putIfAbsent(entry.key, () => entry.value);
          }
        }
      }
      _persistInFlight = null;
      if (!saved && _pendingPersist.isNotEmpty && !_closed) _scheduleResultPersist();
    }
    return saved;
  }

  @override
  void onClose() {
    _closed = true;
    for (final worker in _filterWorkers) {
      worker.dispose();
    }
    _filterWorkers.clear();
    _sourceVisibilityInputs = const [];
    _searchTextByHash = const {};
    _cachedSearchEpoch = -1;
    // Best-effort asynchronous drain; abrupt OS termination is not a flush.
    unawaited(flushTestResults());
    super.onClose();
  }

  /// Marks [config] as working because the tunnel carrying it came up.
  ///
  /// The library badge is fed by [testResults], and nothing used to write a
  /// result on connect - so a config whose probe had failed once kept showing
  /// "✗ Failed" while it was actively carrying traffic. Existing latency and
  /// speed measurements are preserved; only the status is upgraded.
  void markConnected(Config config) {
    final hash = config.getHash();
    final existing = testResults[hash];
    final result = existing == null
        ? TestResult.success(configHash: hash)
        : TestResult(
            configHash: hash,
            status: TestStatus.success,
            testedAt: DateTime.now(),
            latencyMs: existing.latencyMs,
            speedMbps: existing.speedMbps,
            successCount: existing.successCount,
            totalCount: existing.totalCount,
          );
    recordTestResults([result]);
    _log.i('Marked config as working (connected)');
  }

  /// Grows the visible window of the library list.
  void showMoreConfigs() => visibleConfigLimit.value += configPageSize;

  ConfigController({
    required this.configService,
    required this.githubService,
    required this.testerService,
    Logger? logger,
  }) : _log = logger ?? Logger();

  @override
  Future<void> onInit() async {
    super.onInit();
    await initialize();
  }

  Future<void> _initializeLibrary() async {
    if (_closed) return;
    // Anything that changes the config list or the measurements behind the
    // "speed" ordering invalidates the memoised filtered list. Watching the
    // observables covers every write path — loadConfigs, the testers, deletes —
    // without each of them having to remember to invalidate by hand.
    _filterWorkers.add(ever(allConfigs, (_) => _invalidateVisibility()));
    _filterWorkers.add(ever(testResults, (_) => _invalidateResults()));
    // visibleConfigs also depends on which sources are enabled, and toggling a
    // source replaces the list without touching allConfigs - so the cached
    // filter result kept showing a disabled repository's configs until some
    // unrelated change happened to invalidate it.
    _sourceVisibilityInputs = _captureSourceVisibilityInputs();
    _filterWorkers.add(ever(sources, (_) => _onSourcesChanged()));
    _filterWorkers.add(ever(sourceIdByHash, (_) => _invalidateVisibility()));
    _filterWorkers.add(ever(sourceIdsByHash, (_) => _invalidateVisibility()));
    _filterWorkers.add(ever(savedAtByHash, (_) => _invalidateSavedAt()));

    // Persist measurements so a restart does not wipe the tester back to
    // "Untested" for thousands of servers (and connectFastest back to probing
    // blind).
    //
    // All new measurements use recordTestResults; hydration never queues writes.
    _log.i('ConfigController initialized');

    // Hydrate stored measurements before the config list so the UI renders
    // with results on the very first frame.
    final stored = configService.loadTestResults();
    if (stored.isNotEmpty) {
      testResults.addAll(stored);
      _log.i('Restored ${stored.length} stored test results');
    }

    // Load existing data
    await loadConfigs();
    if (!_closed) await loadSources();
  }

  /// Load all configs from storage
  Future<void> loadConfigs() async {
    try {
      isLoading.value = true;
      final snapshot = configService.loadLibrarySnapshot();
      // Publish ownership before exposing the new configs to reactive filters.
      sourceIdByHash.value = snapshot.sourceByHash;
      sourceIdsByHash.value = snapshot.sourcesByHash;
      savedAtByHash.value = snapshot.savedAtByHash;
      allConfigs.value = snapshot.configs;
      _log.i('Loaded ${snapshot.configs.length} configs');
    } catch (_) {
      // A locked/unavailable library must not expose a stale usable snapshot.
      allConfigs.value = [];
      sourceIdByHash.value = {};
      sourceIdsByHash.value = {};
      savedAtByHash.value = {};
      _log.e('Error loading configs');
    } finally {
      isLoading.value = false;
    }
  }

  /// Configs whose source is currently enabled (manual configs — no source —
  /// are always visible).
  ///
  /// Disabling a repository in Settings hides its configs from the library,
  /// the scanner and all testing, but the stored records are untouched:
  /// re-enabling the source brings every config straight back.
  List<Config> get visibleConfigs {
    // Read every Rx even on a cache hit, so Obx retains its subscriptions.
    final profiles = allConfigs;
    final sourceList = sources;
    final owners = sourceIdsByHash;
    final legacyOwners = sourceIdByHash;
    profiles.length;
    sourceList.length;
    owners.length;
    legacyOwners.length;
    final cacheEnabled = _filterWorkers.isNotEmpty;
    if (cacheEnabled && _cachedVisibilityEpoch == _visibilityEpoch) {
      return _visibleCache;
    }
    final enabled = sourceList.where((s) => s.isEnabled).map((s) => s.id).toSet();
    final visible = List<Config>.unmodifiable(profiles.where((c) {
      final hash = c.getHash();
      final ids = owners[hash];
      if (ids != null) return ids.isEmpty || ids.any(enabled.contains);
      final owner = legacyOwners[hash];
      return owner == null || enabled.contains(owner);
    }));
    if (cacheEnabled) {
      _visibleCache = visible;
      _cachedVisibilityEpoch = _visibilityEpoch;
    }
    return visible;
  }

  /// Load all sources
  ///
  /// Stored state must win over the built-in defaults. The old code merged
  /// `[...trusted, ...stored]` and then de-duplicated keeping the *first*
  /// occurrence, so the hardcoded default — which always has `isEnabled: true`
  /// — silently overwrote whatever the user had saved. Turning a repository off
  /// in Settings therefore did nothing: the toggle snapped back on the next
  /// load. Built-in sources are still listed when disabled (they used to vanish
  /// entirely, because `TrustedSources.getEnabled()` filtered them out), so the
  /// switch has something to render in its off position.
  Future<void> loadSources() async {
    try {
      // `trusted-1` / `trusted-2` were the original placeholder sources and
      // point at repositories that have never existed. They were persisted to
      // storage by the first fetch, so an upgraded install would otherwise keep
      // showing two permanently dead entries alongside the real ones.
      const retiredIds = {'trusted-1', 'trusted-2'};

      final stored = <String, ConfigSource>{};
      for (final s in configService.getAllSources()) {
        if (retiredIds.contains(s.id)) {
          await configService.deleteSource(s.id);
          continue;
        }
        stored[s.id] = s;
      }

      final merged = <ConfigSource>[
        // Built-in sources, with the user's own state substituted where it
        // exists.
        for (final defaultSource in TrustedSources.sources)
          stored[defaultSource.id] ?? defaultSource,
        // Anything the user added themselves.
        ...stored.values.where((s) => !TrustedSources.ids.contains(s.id)),
      ];

      sources.value = merged;
      _log.i('Loaded ${merged.length} sources');
    } catch (_) {
      _log.e('Error loading sources');
    }
  }

  /// Enable or disable a source and persist the choice.
  ///
  /// The rebuild assigns a new list to `sources.value` rather than mutating in
  /// place, so the `Obx` around the switch is guaranteed to repaint.
  Future<void> toggleSource(String sourceId, bool enabled) async {
    final index = sources.indexWhere((s) => s.id == sourceId);
    if (index == -1) {
      _log.w('toggleSource: source not found');
      return;
    }

    final updated = sources[index].copyWith(isEnabled: enabled);
    final next = List<ConfigSource>.of(sources);
    next[index] = updated;
    sources.value = next;

    await configService.saveSource(updated);
    _log.i('${enabled ? 'Enabled' : 'Disabled'} source');
    _action(
      enabled ? 'source_enabled' : 'source_disabled',
      {'source': updated.name},
    );
  }

  /// Best-effort action logging: ConfigController has no injected
  /// DebugService, and logging must never break the action itself.
  void _action(String action, [Map<String, dynamic>? details]) {
    try {
      final debug = Get.find<DebugService>();
      debug.logAction(action, details);
    } catch (_) {}
  }

  final Set<String> _sourceFetches = {};

  ConfigSource _currentSource(ConfigSource source) =>
      sources.firstWhereOrNull((s) => s.id == source.id) ?? source;

  /// Fetch configs from a source and save to local storage
  Future<int> fetchFromSource(ConfigSource source) => _fetchFromSource(source);

  Future<int> _fetchFromSource(
    ConfigSource source, {
    void Function()? onBatchWrite,
  }) async {
    if (!_sourceFetches.add(source.id)) return 0;
    try {
      _refreshBegin('Fetching ${source.name}...');
      _log.i('Fetching from source');

      final configs = await githubService.fetchConfigsFromSource(source);
      // A storage failure can occur after some records were written. Mark the
      // batch dirty before attempting persistence, not only after success.
      onBatchWrite?.call();
      final saved = await configService.saveConfigs(
        configs,
        sourceId: source.id,
      );

      // Update source with config count (and clear any previous failure).
      final updated = _currentSource(source).copyWith(
        configCount: configs.length,
        lastFetched: DateTime.now(),
        clearError: true,
      );
      // Keep the in-memory list in step with the saved source, so a source
      // that just failed does not keep showing its old error afterwards.
      final sourceIndex = sources.indexWhere((s) => s.id == source.id);
      if (sourceIndex != -1) {
        final nextSources = List<ConfigSource>.of(sources);
        nextSources[sourceIndex] = updated;
        sources.value = nextSources;
      }

      await configService.saveSource(updated);
      // A populated library remains usable during a bulk refresh. Publish an
      // empty library's first available results early; the batch publishes the
      // final ownership snapshot once all its sources have settled.
      if (onBatchWrite == null || allConfigs.isEmpty) await loadConfigs();

      // An honest update message: `saved` counts only NEW configs (duplicates
      // are coalesced by hash), so "saved 0" is a normal no-change refresh,
      // not a failure — and the old UI either said nothing or implied a big
      // update had landed.
      refreshStatus.value = saved > 0
          ? '${source.name}: +$saved new config(s)'
          : '${source.name}: up to date (no new configs)';
      _action('source_fetched', {
        'source': source.name,
        'fetched': configs.length,
        'new': saved,
      });

      _log.i('Saved $saved configs from source');
      return saved;
    } catch (e) {
      _log.e('Error fetching from source');
      // Record the failure on the source so the Library can tell "every fetch
      // failed" apart from "there are no configs" — the screen used to render
      // the same empty state for both and the user had no way to see why the
      // list was blank (or that a retry might help).
      final reason = e.toString();
      final failed = _currentSource(source).copyWith(
        error: reason.length > 120 ? '${reason.substring(0, 120)}…' : reason,
      );
      final index = sources.indexWhere((s) => s.id == source.id);
      if (index != -1) {
        final next = List<ConfigSource>.of(sources);
        next[index] = failed;
        sources.value = next;
      }
      await configService.saveSource(failed);
      return 0;
    } finally {
      _sourceFetches.remove(source.id);
      _refreshEnd();
    }
  }

  /// Fetch from all enabled sources.
  ///
  /// Sources run concurrently: each one costs up to a couple of dozen HTTP
  /// round-trips when its candidate filenames miss, and running them one after
  /// another turned a single slow/unreachable host into minutes of loading.
  Future<int> fetchFromAllSources({bool force = false}) async {
    final targets = sources
        .where((s) => s.isEnabled && (force || s.needsRefresh))
        .toList();
    if (targets.isEmpty) return 0;

    if (targets.length == 1) return fetchFromSource(targets.single);
    _refreshBegin('Updating ${targets.length} source(s)...');
    var libraryTouched = false;
    try {
      final saved = await Future.wait(
        targets.map((source) => _fetchFromSource(source,
            onBatchWrite: () => libraryTouched = true)),
      );
      return saved.fold<int>(0, (sum, n) => sum + n);
    } finally {
      try {
        if (libraryTouched && !_closed) await loadConfigs();
      } finally {
        _refreshEnd();
      }
    }
  }

  /// Test configs, bounded and concurrent.
  ///
  /// `TesterService.testConfigs` probes strictly one at a time, at up to
  /// 4s x 3 attempts = 12s for an unreachable host. While the built-in sources
  /// 404'd that never mattered because there was nothing to test. With a real
  /// source the first fetch yields ~7.6k configs, so a cold start would have
  /// blocked for hours on the home screen. `testConfigsConcurrently` was
  /// written for this case but never wired up; [limit] additionally bounds the
  /// sample so startup stays responsive.
  Future<void> testAllConfigs({int limit = 150, int concurrency = 8}) async {
    try {
      _refreshBegin('Testing configs...');
      final toTest = visibleConfigs.take(limit).toList();
      _log.i('Testing ${toTest.length} of ${allConfigs.length} configs '
          '(${visibleConfigs.length} visible)');
      _action('batch_test_started', {'configs': toTest.length});

      final results = await testerService.testConfigsConcurrently(
        toTest,
        concurrency: concurrency,
      );

      recordTestResults(results);

      // Calculate rankings
      final rankings = testerService.rankConfigs(results);
      this.rankings.value = rankings;

      _log.i('Tested ${results.length} configs');
    } catch (_) {
      _log.e('Error testing configs');
    } finally {
      _refreshEnd();
    }
  }

  /// Test single config
  Future<void> testConfig(Config config) async {
    try {
      final result = await testerService.testConfig(config);
      recordTestResults([result]);
      _log.i('Tested config');
    } catch (_) {
      _log.e('Error testing config');
    }
  }

  /// Get filtered configs based on active filters.
  ///
  /// Memoised: this runs inside an `Obx` build, so it used to re-copy, re-filter
  /// and re-sort the entire list on every rebuild — thousands of entries, on
  /// every tick of `isLoading`, every stored test result, every filter change.
  /// Visibility and filters always affect the result. Test measurements only
  /// affect speed ordering, and saved dates only affect recently-added order.
  /// Before invalidation listeners are installed, do not reuse cached results.
  List<Config> getFilteredConfigs() {
    final mode = sortBy.value;
    final orderEpoch = switch (mode) {
      'speed' => _resultEpoch,
      'recently_added' => _savedAtEpoch,
      _ => 0,
    };
    final key = (filterProtocol.value, filterSource.value,
        mode, searchQuery.value.trim().toLowerCase(), _visibilityEpoch, orderEpoch);
    // Cache hits still need the same reactive dependencies as a rebuild.
    allConfigs.length;
    sources.length;
    sourceIdByHash.length;
    sourceIdsByHash.length;
    savedAtByHash.length;
    testResults.length;
    if (_filterWorkers.isNotEmpty && key == _filteredCacheKey) return _filteredCache;

    final filtered = _computeFilteredConfigs();
    _filteredCacheKey = _filterWorkers.isNotEmpty ? key : null;
    _filteredCache = filtered;
    // A new result set starts at the first page again, otherwise switching
    // filters would leave you scrolled into a window sized for the old list.
    // Guarded because this runs during a build: writing an Rx unconditionally
    // here would schedule a rebuild on every frame.
    if (visibleConfigLimit.value != configPageSize) {
      visibleConfigLimit.value = configPageSize;
    }
    return filtered;
  }

  /// Reuse normalized display-only text between successive search queries.
  /// Result changes affect ranking, not the searchable corpus. Visibility
  /// changes include source names and ownership and invalidate the corpus.
  Map<String, String> _searchCorpus(List<Config> visible) {
    final cacheEnabled = _filterWorkers.isNotEmpty;
    if (cacheEnabled && _cachedSearchEpoch == _visibilityEpoch) {
      return _searchTextByHash;
    }
    final sourceNames = {
      for (final source in sources) source.id: source.name.toLowerCase(),
    };
    final corpus = <String, String>{};
    for (final config in visible) {
      final hash = config.getHash();
      final sourceIds = sourceIdsByHash[hash] ??
          (sourceIdByHash[hash] == null
              ? const <String>{}
              : {sourceIdByHash[hash]!});
      corpus[hash] = <String>[
        config.displayName,
        config.address,
        config.protocol,
        ...sourceIds.map((id) => sourceNames[id] ?? id),
      ].join(' ').toLowerCase();
    }
    if (cacheEnabled) {
      _searchTextByHash = corpus;
      _cachedSearchEpoch = _visibilityEpoch;
    }
    return corpus;
  }

  List<Config> _computeFilteredConfigs() {
    final visible = visibleConfigs;
    final query = searchQuery.value.trim().toLowerCase();
    final selectedProtocol = filterProtocol.value;
    final selectedSource = filterSource.value;
    final sortMode = sortBy.value;
    final searchable = query.isNotEmpty ? _searchCorpus(visible) : null;

    // Apply the same predicates in one pass, rather than materializing a
    // fresh list for each filter. Cache the selected values outside the loop.
    final filtered = <Config>[];
    for (final config in visible) {
      final hash = config.getHash();
      if (searchable != null && !searchable[hash]!.contains(query)) continue;
      if (selectedProtocol != 'all' && config.protocol != selectedProtocol) {
        continue;
      }
      if (selectedSource != 'all' &&
          !(sourceIdsByHash[hash]?.contains(selectedSource) ??
              sourceIdByHash[hash] == selectedSource)) {
        continue;
      }
      filtered.add(config);
    }

    // Select the comparator once. Keep null handling and tie behavior
    // identical to the existing sort, including unknown sort modes.
    switch (sortMode) {
      case 'speed':
        filtered.sort((a, b) {
          final aMs = testResults[a.getHash()]?.latencyMs;
          final bMs = testResults[b.getHash()]?.latencyMs;
          if (aMs == null && bMs == null) return 0;
          if (aMs == null) return 1;
          if (bMs == null) return -1;
          return aMs.compareTo(bMs);
        });
      case 'name':
        filtered.sort((a, b) => a.displayName.compareTo(b.displayName));
      case 'recently_added':
        filtered.sort((a, b) {
          final aAt = savedAtByHash[a.getHash()];
          final bAt = savedAtByHash[b.getHash()];
          if (aAt == null && bAt == null) return 0;
          if (aAt == null) return 1;
          if (bAt == null) return -1;
          return bAt.compareTo(aAt);
        });
      default:
        filtered.sort((a, b) => 0);
    }
    return filtered;
  }

  /// Independent benchmark order, without Library filter/pagination effects.
  /// Cache unchanged rebuilds while retaining reactive subscriptions on hits.
  List<Config> getBenchmarkConfigs() {
    final visible = visibleConfigs;
    testResults.length;
    final cacheEnabled = _filterWorkers.isNotEmpty;
    if (cacheEnabled && _cachedBenchmarkEpoch == _measurementEpoch) {
      return _benchmarkCache;
    }
    final sorted = List<Config>.of(visible)
      ..sort((a, b) {
        final aMs = testResults[a.getHash()]?.latencyMs ?? (1 << 30);
        final bMs = testResults[b.getHash()]?.latencyMs ?? (1 << 30);
        return aMs.compareTo(bMs);
      });
    final result = List<Config>.unmodifiable(sorted);
    if (cacheEnabled) {
      _benchmarkCache = result;
      _cachedBenchmarkEpoch = _measurementEpoch;
    }
    return result;
  }

  /// Get top N working configs, lowest latency first
  List<Config> getTopConfigs({int limit = 5}) {
    // visibleConfigs, not allConfigs: this feeds the "Fastest Configuration"
    // banner and the speed test, so reading the raw list surfaced configs from
    // disabled or untrusted repositories - the exact isolation the source
    // toggles are supposed to provide.
    final visible = visibleConfigs;
    if (limit == 1) {
      // The benchmark banner only needs the minimum. Do not allocate and sort
      // the entire working library on every reactive result update.
      // Read the observable even on hits, retaining the Obx subscription.
      testResults.length;
      final cacheEnabled = _filterWorkers.isNotEmpty;
      if (cacheEnabled && _cachedFastestEpoch == _measurementEpoch) {
        final cached = _fastestCache;
        return cached == null ? [] : [cached];
      }
      Config? fastest;
      int? fastestMs;
      for (final config in visible) {
        final result = testResults[config.getHash()];
        if (result?.isWorking != true) continue;
        final latency = result!.latencyMs ?? (1 << 30);
        if (fastestMs == null || latency < fastestMs) {
          fastest = config;
          fastestMs = latency;
        }
      }
      // Equal latency retains the first visible profile. Return a fresh
      // list so consumers cannot mutate the cached selection.
      if (cacheEnabled) {
        _cachedFastestEpoch = _measurementEpoch;
        _fastestCache = fastest;
      }
      return fastest == null ? [] : [fastest];
    }
    final working = visible
        .where((c) => testResults[c.getHash()]?.isWorking ?? false)
        .toList()
      ..sort((a, b) {
        final aMs = testResults[a.getHash()]?.latencyMs ?? 1 << 30;
        final bMs = testResults[b.getHash()]?.latencyMs ?? 1 << 30;
        return aMs.compareTo(bMs);
      });

    return working.take(limit).toList();
  }

  /// Add custom source
  /// Returns the created source, or null when the add failed.
  ///
  /// Returning a bool pushed the "which source was just added?" question onto
  /// the caller, which guessed `sources.last` — a list that is neither sorted
  /// nor guaranteed to end with the new entry, so adding a repository could
  /// fetch (and attribute configs to) a completely different source.
  Future<ConfigSource?> addCustomSource({
    required String name,
    required String owner,
    required String repo,
    String? branch,
  }) async {
    try {
      final source = ConfigSource(
        id: 'custom_${DateTime.now().millisecondsSinceEpoch}',
        name: name,
        owner: owner,
        repo: repo,
        branch: branch ?? 'main',
        type: SourceType.userAdded,
        isEnabled: true,
      );

      await configService.saveSource(source);
      await loadSources();

      _log.i('Added custom source');
      return source;
    } catch (e) {
      _log.e('Error adding source');
      return null;
    }
  }

  /// Remove source
  Future<bool> removeSource(String sourceId) async {
    // Do not allow a pending refresh to resurrect a deleted source.
    if (_sourceFetches.contains(sourceId)) return false;
    try {
      // Deleting from storage is what actually removes it: dropping it from the
      // in-memory list alone means the next loadSource() brings it back.
      final name = sources.firstWhereOrNull((s) => s.id == sourceId)?.name;
      sources.removeWhere((s) => s.id == sourceId);
      await configService.deleteSource(sourceId);
      _log.i('Removed source');
      _action('source_removed', {'source': name ?? sourceId});
      return true;
    } catch (e) {
      _log.e('Error removing source');
      return false;
    }
  }

  /// Tests ONE config on demand (config detail sheet).
  ///
  /// States exposed through [testingHashes] and [testResults]: the sheet can
  /// show idle → testing (animated bar) → OK (latency) / Failed (reason).
  /// The result is stored through the same path as batch tests, so it is
  /// persisted and feeds the rankings and stats.
  Future<TestResult?> testSingleConfig(Config config) async {
    final hash = config.getHash();
    if (testingHashes.contains(hash)) return null;
    testingHashes.add(hash);
    try {
      final result = await testerService.testConfig(config);
      recordTestResults([result]);
      _action('config_tested', {
        'config': config.displayName,
        'ok': result.isWorking,
        'latency': result.latencyMs,
      });
      return result;
    } catch (e) {
      _log.e('Single config test failed');
      return null;
    } finally {
      testingHashes.remove(hash);
    }
  }

  /// Delete config
  Future<bool> deleteConfig(Config config) async {
    _action('config_deleted', {'config': config.displayName});
    try {
      // The service reports whether the record was actually removed; this
      // method used to discard that and return true regardless, so the
      // Library said "removed" even when the delete had failed.
      final removed = await configService.deleteConfig(config.getHash());
      if (!removed) {
        _log.w('Storage did not delete config');
        return false;
      }
      final hash = config.getHash();
      // The detail sheet may retain a pre-refresh instance of this profile.
      allConfigs.removeWhere((stored) => stored.getHash() == hash);
      testResults.remove(hash);
      _pendingPersist.remove(hash);

      // A deleted config must not stay "connected". The tunnel kept running
      // with no library record behind it, so the UI showed a live session for
      // a config the user had just removed - and reconnecting was impossible
      // because the selection pointed at something that no longer existed.
      try {
        final connection = Get.find<ConnectionController>();
        if (connection.isConnected &&
            connection.selectedConfig.value?.getHash() == config.getHash()) {
          _log.i('Deleting the active config - disconnecting first');
          await connection.disconnect();
        }
      } catch (_) {
        // No connection controller (tests, or startup ordering): nothing to do.
      }

      _log.i('Deleted config');
      return true;
    } catch (e) {
      _log.e('Error deleting config');
      return false;
    }
  }

  /// Get config statistics
  Map<String, dynamic> getStats() {
    final visible = visibleConfigs;
    final results = testResults;
    results.length;
    final storedCount = allConfigs.length;
    final sourceList = sources;
    sourceList.length;
    final cacheEnabled = _filterWorkers.isNotEmpty;
    if (cacheEnabled && _cachedStatsEpoch == _measurementEpoch) return _statsCache;
    var tested = 0;
    var working = 0;
    final protocols = <String>{};
    for (final config in visible) {
      protocols.add(config.protocol);
      final result = results[config.getHash()];
      if (result != null) {
        tested++;
        if (result.isWorking) working++;
      }
    }
    final stats = Map<String, dynamic>.unmodifiable({
      // What the user can see and use right now — NOT the raw stored count,
      // which includes configs from disabled sources.
      'total': visible.length,
      'stored': storedCount,
      'tested': tested,
      'working': working,
      'protocols': List<String>.unmodifiable(protocols),
      'sources': sourceList.where((s) => s.isEnabled).length,
      'average_reliability':
        testerService.getAverageReliability(results.values.toList()),
    });
    if (cacheEnabled) {
      _statsCache = stats;
      _cachedStatsEpoch = _measurementEpoch;
    }
    return stats;
  }
}

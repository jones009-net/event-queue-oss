import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../data/queue_repository.dart';
import '../../domain/track.dart';
import '../../domain/playlist.dart';

enum LibraryView { none, search, manage }

enum DeliveryStatus { pending, confirmed, failed, unknown, blocked }

class QueueDelivery {
  QueueDelivery(this.track, this.requestId, {this.planned = false});
  final bool planned;
  final Track track;
  final String requestId;
  DeliveryStatus status = DeliveryStatus.pending;
  String? message;
}

/// Last-known membership, independent of played history or old delivery receipts.
class QueuePresence {
  const QueuePresence({
    this.queuedCount = 0,
    this.plannedCount = 0,
    this.sendingCount = 0,
    this.pending = false,
    this.uncertain = false,
    this.stale = false,
  });

  final int queuedCount;
  final int plannedCount;
  final int sendingCount;
  final bool pending;
  final bool uncertain;
  final bool stale;
  bool get hasKnownPresence => queuedCount > 0 || plannedCount > 0;
  bool get hasActivity =>
      hasKnownPresence || sendingCount > 0 || pending || uncertain;
}

class QueueController extends ChangeNotifier {
  QueueController(this.repository);
  final QueueRepository repository;
  QueueSnapshot? snapshot;
  bool queueMoveBusy = false;
  bool _queueMovePending = false;
  bool _queueOrderUnverified = false;
  String? _uncertainQueueRevision;
  String? queueMoveNotice;
  final Set<String> _uncertainQueueRemovals = {};
  bool get isNativeQueue =>
      connection?.queueSource == 'native-queue' ||
      snapshot?.capabilities.isNativeQueue == true;
  bool get _canMutateQueue =>
      isNativeQueue &&
      snapshot?.revision?.isNotEmpty == true &&
      !queueMoveBusy &&
      !_queueOrderUnverified &&
      _uncertainQueueRevision == null &&
      !submitting &&
      !planBusy &&
      !refreshing &&
      _queueRefresh == null &&
      queueError == null;
  bool get canEditQueue =>
      _canMutateQueue && snapshot?.capabilities.reorder == true;
  bool canRemoveQueue(QueueItem entry) =>
      _canMutateQueue &&
      snapshot?.capabilities.remove == true &&
      !_uncertainQueueRemovals.contains(entry.id) &&
      snapshot!.items.any(
        (current) =>
            current.id == entry.id && current.track.id == entry.track.id,
      );
  bool canDragQueue(int index) =>
      canEditQueue && index >= 0 && index < snapshot!.items.length;
  bool canReorderQueue(int oldIndex, int newIndex) {
    final length = snapshot?.items.length ?? 0;
    if (!canDragQueue(oldIndex) || newIndex < 0 || newIndex > length) {
      return false;
    }
    return (newIndex > oldIndex ? newIndex - 1 : newIndex) != oldIndex;
  }

  PlayedHistorySnapshot? history;
  String? historyError;
  bool refreshingHistory = false;
  Future<void>? _historyRefresh;
  bool _historyRefreshAgain = false;
  int _historyVersion = 0;
  DateTime? lastPlayedAt(Track track) => history?.items[track.id];
  int? playCount(Track track) => history?.counts[track.id];
  bool countIsMinimum(Track track) =>
      history?.minimumCounts.contains(track.id) ?? false;
  PlanSnapshot? plan;
  bool planningMode = false;
  bool refreshingPlan = false;
  bool planBusy = false;
  String? planError;
  String? planNotice;
  Future<void>? _planRefresh;
  bool _planRefreshAgain = false;
  int _planVersion = 0;
  final Set<String> _uncertainPlanEntries = {};
  String? _sendingPlanEntryId;

  QueueSnapshot? _presenceQueueSnapshot;
  PlanSnapshot? _presencePlanSnapshot;
  final Map<String, int> _queuedTrackCounts = {};
  final Map<String, int> _plannedTrackCounts = {};
  final Map<String, int> _sendingTrackCounts = {};
  final Set<String> _unknownPlanTrackIds = {};
  final Map<String, PlanItem> _planEntriesById = {};

  void _indexPresenceLists() {
    if (!identical(snapshot, _presenceQueueSnapshot)) {
      _presenceQueueSnapshot = snapshot;
      _queuedTrackCounts.clear();
      for (final entry in snapshot?.items ?? <QueueItem>[]) {
        _queuedTrackCounts.update(
          entry.track.id,
          (value) => value + 1,
          ifAbsent: () => 1,
        );
      }
    }
    if (!identical(plan, _presencePlanSnapshot)) {
      _presencePlanSnapshot = plan;
      _plannedTrackCounts.clear();
      _sendingTrackCounts.clear();
      _unknownPlanTrackIds.clear();
      _planEntriesById.clear();
      for (final entry in plan?.items ?? <PlanItem>[]) {
        final id = entry.item.track.id;
        _planEntriesById[entry.id] = entry;
        if (entry.pending) {
          _plannedTrackCounts.update(
            id,
            (value) => value + 1,
            ifAbsent: () => 1,
          );
        } else if (entry.status == 'sending') {
          _sendingTrackCounts.update(
            id,
            (value) => value + 1,
            ifAbsent: () => 1,
          );
        } else if (entry.status == 'unknown') {
          _unknownPlanTrackIds.add(id);
        }
      }
    }
  }

  /// Uses already loaded lists. Their immutable snapshots are indexed once,
  /// rather than scanning a long plan for every displayed playlist row.
  QueuePresence queuePresence(Track track) {
    _indexPresenceLists();
    final queued = _queuedTrackCounts[track.id] ?? 0;
    var planned = isNativeQueue ? 0 : _plannedTrackCounts[track.id] ?? 0;
    var sending = isNativeQueue ? 0 : _sendingTrackCounts[track.id] ?? 0;
    var uncertainPlan =
        !isNativeQueue && _unknownPlanTrackIds.contains(track.id);
    for (final entryId in _uncertainPlanEntries) {
      final entry = _planEntriesById[entryId];
      if (isNativeQueue || entry == null || entry.item.track.id != track.id) {
        continue;
      }
      uncertainPlan = true;
      if (entry.pending) planned--;
      if (entry.status == 'sending') sending--;
    }
    final localSend = isNativeQueue
        ? null
        : _planEntriesById[_sendingPlanEntryId];
    if (localSend != null &&
        localSend.item.track.id == track.id &&
        localSend.pending &&
        !_uncertainPlanEntries.contains(localSend.id)) {
      planned--;
      sending++;
    }
    final pending = deliveries.any(
      (item) =>
          item.track.id == track.id && item.status == DeliveryStatus.pending,
    );
    final uncertainDelivery = deliveries.any(
      (item) =>
          item.track.id == track.id && item.status == DeliveryStatus.unknown,
    );
    return QueuePresence(
      queuedCount: queued,
      plannedCount: planned,
      sendingCount: sending,
      pending: pending,
      uncertain: uncertainPlan || uncertainDelivery,
      stale:
          queued > 0 && queueError != null ||
          (planned > 0 || sending > 0 || uncertainPlan) && planError != null,
    );
  }

  bool get planningAvailable =>
      !isNativeQueue && plan?.revision.isNotEmpty == true;
  bool get canEditPlan =>
      planningAvailable &&
      !planBusy &&
      !submitting &&
      !refreshingPlan &&
      planError == null;
  bool get canSendPlan =>
      canEditPlan &&
      plan!.items.isNotEmpty &&
      plan!.items.first.pending &&
      !_uncertainPlanEntries.contains(plan!.items.first.id);

  void setPlanningMode(bool value) {
    if (submitting ||
        planBusy ||
        queueMoveBusy ||
        isNativeQueue ||
        value && !planningAvailable) {
      return;
    }
    planningMode = value;
    _changed();
  }

  bool canMovePlan(int index, int direction) {
    final items = plan?.items;
    final target = index + direction;
    return canEditPlan &&
        items != null &&
        index >= 0 &&
        index < items.length &&
        target >= 0 &&
        target < items.length &&
        items[index].pending &&
        items[target].pending &&
        !_uncertainPlanEntries.contains(items[index].id) &&
        !_uncertainPlanEntries.contains(items[target].id);
  }

  bool canDragPlan(int index) {
    final items = plan?.items;
    return canEditPlan &&
        items != null &&
        index >= 0 &&
        index < items.length &&
        items[index].pending &&
        !_uncertainPlanEntries.contains(items[index].id);
  }

  bool canReorderPlan(int oldIndex, int newIndex) {
    final items = plan?.items;
    if (!canDragPlan(oldIndex) ||
        items == null ||
        newIndex < 0 ||
        newIndex > items.length) {
      return false;
    }
    final destination = newIndex > oldIndex ? newIndex - 1 : newIndex;
    if (destination == oldIndex) return false;
    // In-flight and uncertain entries are barriers, including a locked head.
    // Reordering the other pending entries must never bypass such a request.
    for (
      var index = min(oldIndex, destination);
      index <= max(oldIndex, destination);
      index++
    ) {
      if (!items[index].pending ||
          _uncertainPlanEntries.contains(items[index].id)) {
        return false;
      }
    }
    return true;
  }

  bool canRemovePlan(PlanItem item) =>
      canEditPlan && item.pending && !_uncertainPlanEntries.contains(item.id);

  QueueConnection? connection;
  bool get isSpotify => (connection?.mode ?? snapshot?.mode) == 'spotify';
  List<Track> results = [];
  final List<QueueDelivery> deliveries = [];
  bool searching = false;
  bool refreshing = false;
  String? searchError;
  String? queueError;
  int _searchVersion = 0;
  int _queueVersion = 0;
  PlaylistLibrarySnapshot? library;
  LibraryView libraryView = LibraryView.none;
  bool refreshingLibrary = false;
  bool libraryBusy = false;
  String? libraryError;
  String? libraryNotice;
  Future<void>? _libraryRefresh;
  bool _libraryRefreshAgain = false;
  int _libraryVersion = 0;
  String playlistSearchQuery = '';
  List<PlaylistSummary> playlistSearchResults = [];
  bool searchingPlaylists = false;
  String? playlistSearchError;
  int? nextPlaylistSearchOffset;
  int _playlistSearchVersion = 0;

  List<PlaylistSummary> get allPlaylists {
    final combined = {for (final playlist in playlists) playlist.id: playlist};
    for (final playlist in library?.added ?? <PlaylistSummary>[]) {
      combined.putIfAbsent(playlist.id, () => playlist);
    }
    return combined.values.toList();
  }

  List<PlaylistSummary> get visiblePlaylists =>
      libraryError != null && library == null
      ? []
      : allPlaylists
            .where(
              (playlist) =>
                  !(library?.hiddenIds.contains(playlist.id) ?? false),
            )
            .toList();
  Set<String> get hiddenPlaylistsWithoutMetadata =>
      (library?.hiddenIds ?? <String>{}).difference(
        allPlaylists.map((playlist) => playlist.id).toSet(),
      );
  bool get canEditLibrary =>
      library?.canEdit == true &&
      library!.revision.isNotEmpty &&
      !libraryBusy &&
      !refreshingLibrary &&
      _libraryRefresh == null &&
      libraryError == null;
  bool isPlaylistVisible(String id) =>
      !(library?.hiddenIds.contains(id) ?? false);
  bool containsPlaylist(String id) =>
      allPlaylists.any((playlist) => playlist.id == id);

  List<PlaylistSummary> playlists = [];
  bool loadingPlaylists = false;
  String? playlistsError;
  int? nextPlaylistsOffset;
  PlaylistSummary? selectedPlaylist;
  List<Track> playlistTracks = [];
  bool loadingPlaylistTracks = false;
  String? playlistTracksError;
  int? nextPlaylistTracksOffset;
  int _playlistsVersion = 0;
  int _playlistTracksVersion = 0;
  Track? selectedRadioSeed;
  RadioPage? radioPage;
  List<Track> radioTracks = [];
  bool loadingRadio = false;
  String? radioError;
  int? nextRadioOffset;
  int _radioVersion = 0;
  bool _disposed = false;
  StreamSubscription<void>? _updates;
  Timer? _refreshTimer;
  Future<void>? _queueRefresh;
  bool _refreshAgain = false;

  bool _addInFlight = false;
  bool get submitting =>
      _addInFlight ||
      deliveries.any((item) => item.status == DeliveryStatus.pending);
  bool canAdd(Track track) =>
      (planningMode
          ? planningAvailable && planError == null && !refreshingPlan
          : snapshot != null && queueError == null && !refreshing) &&
      !planBusy &&
      !queueMoveBusy &&
      !submitting &&
      !deliveries.any(
        (item) =>
            item.track.id == track.id && item.status == DeliveryStatus.unknown,
      );

  Future<void> initialize() async {
    try {
      connection = await repository.connection();
    } catch (_) {
      /* Reads below show concrete errors. */
    }
    if (_disposed) return;
    _changed();
    _updates = repository.watchQueue().listen(
      (_) => _queueChanged(),
      onError: (Object _) {},
    );
    await Future.wait([
      search(''),
      refreshQueue(),
      refreshPlan(),
      refreshHistory(),
      loadPlaylists(),
      refreshLibrary(),
    ]);
  }

  void showPlaylistSearch() {
    libraryView = LibraryView.search;
    _changed();
    if (library == null || libraryError != null) unawaited(refreshLibrary());
  }

  void showLibraryManager() {
    libraryView = LibraryView.manage;
    _changed();
    unawaited(refreshLibrary());
    if (playlists.isEmpty) unawaited(loadPlaylists());
  }

  void closeLibraryView() {
    libraryView = LibraryView.none;
    _changed();
  }

  Future<void> searchPlaylists(String query, {bool more = false}) async {
    if (_disposed ||
        more && (searchingPlaylists || nextPlaylistSearchOffset == null)) {
      return;
    }
    final normalized = query.trim();
    final offset = more ? nextPlaylistSearchOffset! : 0;
    final version = ++_playlistSearchVersion;
    playlistSearchQuery = normalized;
    if (!more) {
      playlistSearchResults = [];
      nextPlaylistSearchOffset = null;
    }
    playlistSearchError = null;
    if (normalized.isEmpty) {
      searchingPlaylists = false;
      _changed();
      return;
    }
    if (normalized.length > 100 || offset > 1000) {
      searchingPlaylists = false;
      playlistSearchError =
          'Bitte einen Suchbegriff mit höchstens 100 Zeichen verwenden.';
      _changed();
      return;
    }
    searchingPlaylists = true;
    _changed();
    try {
      final page = await repository.searchPlaylists(normalized, offset: offset);
      if (_disposed || version != _playlistSearchVersion) return;
      final combined = more
          ? [...playlistSearchResults, ...page.items]
          : page.items;
      playlistSearchResults = {
        for (final playlist in combined) playlist.id: playlist,
      }.values.toList();
      nextPlaylistSearchOffset = page.nextOffset;
    } catch (error) {
      if (_disposed || version != _playlistSearchVersion) return;
      playlistSearchError = _message(error, 'Playlistsuche fehlgeschlagen.');
    } finally {
      if (!_disposed && version == _playlistSearchVersion) {
        searchingPlaylists = false;
        _changed();
      }
    }
  }

  Future<void> refreshLibrary({bool background = false}) async {
    if (_disposed) return;
    if (libraryBusy) {
      _libraryRefreshAgain = true;
      return;
    }
    if (_libraryRefresh != null) {
      _libraryRefreshAgain = true;
      await _libraryRefresh;
      return;
    }
    final completion = Completer<void>();
    _libraryRefresh = completion.future;
    final version = ++_libraryVersion;
    if (!background || library == null) refreshingLibrary = true;
    _changed();
    try {
      final latest = await repository.library();
      if (_disposed || version != _libraryVersion) return;
      library = latest;
      libraryError = null;
    } catch (error) {
      if (_disposed || version != _libraryVersion) return;
      libraryError = _message(
        error,
        'Bibliothekseinstellungen konnten nicht geladen werden.',
      );
    } finally {
      _libraryRefresh = null;
      completion.complete();
      if (!_disposed) {
        refreshingLibrary = false;
        _changed();
        if (_libraryRefreshAgain) {
          _libraryRefreshAgain = false;
          unawaited(refreshLibrary(background: true));
        }
      }
    }
  }

  Future<bool> addPlaylistReference(String reference) async {
    String id;
    try {
      id = playlistIdFromReference(
        reference,
        allowDemo: library?.mode == 'demo',
      );
    } on FormatException catch (error) {
      libraryNotice = error.message;
      _changed();
      return false;
    }
    if (!canEditLibrary) return false;
    if (containsPlaylist(id)) {
      if (!isPlaylistVisible(id)) return setPlaylistVisibility(id, true);
      libraryNotice =
          'Diese Playlist ist bereits in der Event-Q-Bibliothek sichtbar.';
      _changed();
      return true;
    }
    final revision = library!.revision;
    return _editLibrary(
      () => repository.addLibrary(
        id,
        revision: revision,
        requestId: _requestId(),
        allowDemo: library?.mode == 'demo',
      ),
      success: 'Playlist zur Event-Q-Bibliothek hinzugefügt.',
    );
  }

  Future<bool> setPlaylistVisibility(String id, bool visible) async {
    if (!canEditLibrary) return false;
    final revision = library!.revision;
    return _editLibrary(
      () => repository.setLibraryVisibility(
        id,
        visible: visible,
        revision: revision,
        requestId: _requestId(),
      ),
      success: visible
          ? 'Playlist in Event-Q eingeblendet.'
          : 'Playlist in Event-Q ausgeblendet.',
    );
  }

  Future<bool> _editLibrary(
    Future<PlaylistLibrarySnapshot> Function() operation, {
    required String success,
  }) async {
    libraryBusy = true;
    libraryNotice = null;
    _libraryVersion++;
    _changed();
    var saved = false;
    try {
      final latest = await operation();
      if (_disposed) return false;
      library = latest;
      libraryError = null;
      libraryNotice = success;
      saved = true;
    } catch (error) {
      if (_disposed) return false;
      libraryNotice = _message(
        error,
        'Bibliotheksänderung nicht bestätigt. Bitte den aktuellen Stand laden.',
      );
      _libraryRefreshAgain = true;
    } finally {
      if (!_disposed) {
        libraryBusy = false;
        _changed();
        if (_libraryRefreshAgain) {
          _libraryRefreshAgain = false;
          await refreshLibrary(background: true);
        }
        _flushChanges();
      }
    }
    return saved;
  }

  Future<void> loadPlaylists({bool more = false}) async {
    if (_disposed ||
        loadingPlaylists ||
        (more && nextPlaylistsOffset == null)) {
      return;
    }
    final offset = more ? nextPlaylistsOffset! : 0;
    final version = ++_playlistsVersion;
    loadingPlaylists = true;
    playlistsError = null;
    _changed();
    try {
      final page = await repository.playlists(offset: offset);
      if (_disposed || version != _playlistsVersion) return;
      final combined = more ? [...playlists, ...page.items] : page.items;
      playlists = {for (final item in combined) item.id: item}.values.toList();
      nextPlaylistsOffset = page.nextOffset;
    } catch (error) {
      if (_disposed || version != _playlistsVersion) return;
      playlistsError = _message(
        error,
        'Playlists konnten nicht geladen werden.',
      );
    } finally {
      if (!_disposed && version == _playlistsVersion) {
        loadingPlaylists = false;
        _changed();
      }
    }
  }

  Future<void> openPlaylist(PlaylistSummary playlist) async {
    if (_disposed) return;
    if (selectedRadioSeed != null) closeRadio();
    libraryView = LibraryView.none;
    selectedPlaylist = playlist;
    playlistTracks = [];
    playlistTracksError = null;
    nextPlaylistTracksOffset = null;
    loadingPlaylistTracks = false;
    _playlistTracksVersion++;
    _searchVersion++;
    searching = false;
    searchError = null;
    _changed();
    await loadPlaylistTracks();
  }

  Future<void> loadPlaylistTracks({bool more = false}) async {
    final selected = selectedPlaylist;
    if (_disposed ||
        selected == null ||
        loadingPlaylistTracks ||
        (more && nextPlaylistTracksOffset == null)) {
      return;
    }
    final offset = more ? nextPlaylistTracksOffset! : 0;
    final version = ++_playlistTracksVersion;
    loadingPlaylistTracks = true;
    playlistTracksError = null;
    _changed();
    try {
      final page = await repository.playlistTracks(selected.id, offset: offset);
      if (_disposed ||
          version != _playlistTracksVersion ||
          selectedPlaylist?.id != selected.id) {
        return;
      }
      playlistTracks = more ? [...playlistTracks, ...page.items] : page.items;
      nextPlaylistTracksOffset = page.nextOffset;
    } catch (error) {
      if (_disposed || version != _playlistTracksVersion) return;
      playlistTracksError = _message(
        error,
        'Playlist-Titel konnten nicht geladen werden.',
      );
    } finally {
      if (!_disposed && version == _playlistTracksVersion) {
        loadingPlaylistTracks = false;
        _changed();
      }
    }
  }

  void closePlaylist() {
    selectedPlaylist = null;
    playlistTracks = [];
    playlistTracksError = null;
    loadingPlaylistTracks = false;
    nextPlaylistTracksOffset = null;
    _playlistTracksVersion++;
    _changed();
  }

  Future<void> openRadio(Track seed) async {
    if (_disposed) return;
    libraryView = LibraryView.none;
    selectedRadioSeed = seed;
    radioPage = null;
    radioTracks = [];
    radioError = null;
    nextRadioOffset = null;
    loadingRadio = false;
    _radioVersion++;
    _changed();
    await loadRadio();
  }

  Future<void> loadRadio({bool more = false}) async {
    final seed = selectedRadioSeed;
    if (_disposed ||
        seed == null ||
        loadingRadio ||
        more && nextRadioOffset == null) {
      return;
    }
    final offset = more ? nextRadioOffset! : 0;
    final version = ++_radioVersion;
    loadingRadio = true;
    radioError = null;
    _changed();
    try {
      final page = await repository.radio(seed.id, offset: offset);
      if (_disposed ||
          version != _radioVersion ||
          selectedRadioSeed?.id != seed.id) {
        return;
      }
      if (page.seedTrackId != seed.id) {
        throw const QueueRequestException(
          'Song-Radio passt nicht zum ausgewählten Titel.',
        );
      }
      radioPage = page;
      radioTracks = more ? [...radioTracks, ...page.items] : page.items;
      nextRadioOffset = page.nextOffset;
    } catch (error) {
      if (_disposed || version != _radioVersion) return;
      radioError = _message(error, 'Song-Radio konnte nicht geladen werden.');
    } finally {
      if (!_disposed && version == _radioVersion) {
        loadingRadio = false;
        _changed();
      }
    }
  }

  void closeRadio() {
    selectedRadioSeed = null;
    radioPage = null;
    radioTracks = [];
    radioError = null;
    nextRadioOffset = null;
    loadingRadio = false;
    _radioVersion++;
    _changed();
  }

  Future<void> search(String query) async {
    libraryView = LibraryView.none;
    if (selectedRadioSeed != null) closeRadio();
    if (selectedPlaylist != null) closePlaylist();
    final version = ++_searchVersion;
    searching = true;
    searchError = null;
    results = [];
    _changed();
    try {
      final found = await repository.search(query.trim());
      if (_disposed || version != _searchVersion) return;
      results = found;
    } catch (error) {
      if (_disposed || version != _searchVersion) return;
      searchError = _message(error, 'Titelsuche fehlgeschlagen.');
    } finally {
      if (!_disposed && version == _searchVersion) {
        searching = false;
        _changed();
      }
    }
  }

  Future<void> refreshQueue({bool background = false}) async {
    if (_disposed) return;
    if (_queueMovePending) {
      _refreshAgain = true;
      return;
    }
    _refreshTimer?.cancel();
    _refreshTimer = null;
    if (_queueRefresh != null) {
      _refreshAgain = true;
      await _queueRefresh;
      return;
    }
    final completion = Completer<void>();
    _queueRefresh = completion.future;
    final version = ++_queueVersion;
    if (!background || snapshot == null) {
      refreshing = true;
      queueError = null;
      _changed();
    }
    try {
      final latest = await repository.queue();
      if (_disposed || version != _queueVersion) return;
      snapshot = latest;
      if (isNativeQueue) planningMode = false;
      _queueOrderUnverified = false;
      if (_uncertainQueueRevision != null &&
          latest.revision != _uncertainQueueRevision) {
        _uncertainQueueRevision = null;
      }
      queueError = null;
    } catch (error) {
      if (_disposed || version != _queueVersion) return;
      queueError = _message(
        error,
        'Warteschlange konnte nicht geladen werden.',
      );
    } finally {
      _queueRefresh = null;
      completion.complete();
      if (!_disposed) {
        refreshing = false;
        _changed();
        if (_refreshAgain) {
          _refreshAgain = false;
          _queueChanged();
        }
      }
    }
  }

  Future<void> refreshHistory({bool background = false}) async {
    if (_disposed) return;
    if (_historyRefresh != null) {
      _historyRefreshAgain = true;
      await _historyRefresh;
      return;
    }
    final completion = Completer<void>();
    _historyRefresh = completion.future;
    final version = ++_historyVersion;
    if (!background || history == null) {
      refreshingHistory = true;
      _changed();
    }
    try {
      final latest = await repository.history();
      if (_disposed || version != _historyVersion) return;
      history = latest;
      historyError = null;
    } catch (error) {
      if (_disposed || version != _historyVersion) return;
      historyError = _message(
        error,
        'Abendverlauf konnte nicht geladen werden.',
      );
    } finally {
      _historyRefresh = null;
      completion.complete();
      if (!_disposed) {
        refreshingHistory = false;
        _changed();
        if (_historyRefreshAgain) {
          _historyRefreshAgain = false;
          unawaited(refreshHistory(background: true));
        }
      }
    }
  }

  Future<void> refreshPlan({bool background = false}) async {
    if (_disposed || isNativeQueue) return;
    if (_planRefresh != null) {
      _planRefreshAgain = true;
      await _planRefresh;
      return;
    }
    final completion = Completer<void>();
    _planRefresh = completion.future;
    final version = ++_planVersion;
    if (!background || plan == null) {
      refreshingPlan = true;
      _changed();
    }
    try {
      final latest = await repository.plan();
      if (_disposed || version != _planVersion) return;
      plan = latest;
      planError = null;
    } catch (error) {
      if (_disposed || version != _planVersion) return;
      planError = _message(error, 'Planungsliste konnte nicht geladen werden.');
    } finally {
      _planRefresh = null;
      completion.complete();
      if (!_disposed) {
        refreshingPlan = false;
        _changed();
        if (_planRefreshAgain) {
          _planRefreshAgain = false;
          unawaited(refreshPlan(background: true));
        }
      }
    }
  }

  /// Reorders the real Spotify queue by native entry UID, never by track ID.
  /// Flutter's transient drag is not committed locally; only a fresh read wins.
  Future<void> reorderQueue(
    int oldIndex,
    int newIndex, {
    String? expectedEntryId,
    String? expectedRevision,
  }) async {
    if (_disposed) return;
    final current = snapshot;
    if (current == null || !isNativeQueue) return;
    final staleDrag =
        expectedRevision != null && expectedRevision != current.revision ||
        expectedEntryId != null &&
            (oldIndex < 0 ||
                oldIndex >= current.items.length ||
                current.items[oldIndex].id != expectedEntryId);
    if (staleDrag) {
      queueMoveNotice = 'Die Spotify-Warteschlange wurde während des Ziehens geändert. Bitte erneut verschieben.';
      _changed();
      await refreshQueue(background: true);
      return;
    }
    if (!canReorderQueue(oldIndex, newIndex)) return;
    final destination = newIndex > oldIndex ? newIndex - 1 : newIndex;
    final remaining = [...current.items]..removeAt(oldIndex);
    final beforeId = destination < remaining.length
        ? remaining[destination].id
        : null;
    queueMoveBusy = true;
    _queueMovePending = true;
    _queueOrderUnverified = true;
    queueMoveNotice = null;
    _queueVersion++;
    _changed();
    try {
      await repository.moveQueue(
        entryId: current.items[oldIndex].id,
        beforeId: beforeId,
        revision: current.revision!,
        requestId: _requestId(),
      );
    } catch (error) {
      if (_disposed) return;
      final unknown = error is! QueueRequestException || error.deliveryUnknown;
      if (unknown) {
        _uncertainQueueRevision = current.revision;
        queueMoveNotice = 'Verschieben unklar. Spotify prüfen; keine automatische Wiederholung. Bis zu einem neuen bestätigten Stand bleibt Verschieben gesperrt.';
      } else {
        queueMoveNotice = _message(
          error,
          'Verschieben wurde abgelehnt. Der aktuelle Stand wird geladen.',
        );
      }
    } finally {
      _queueMovePending = false;
      if (!_disposed) {
        await refreshQueue(background: true);
        if (!_disposed) {
          queueMoveBusy = false;
          _changed();
          _flushChanges();
        }
      }
    }
  }

  Future<void> removeQueue(QueueItem entry, {String? expectedRevision}) async {
    if (_disposed || !isNativeQueue) return;
    final current = snapshot;
    if (current == null) return;
    if (expectedRevision != null && expectedRevision != current.revision ||
        !current.items.any(
          (item) => item.id == entry.id && item.track.id == entry.track.id,
        )) {
      queueMoveNotice = 'Die Spotify-Warteschlange wurde inzwischen geändert. Bitte den aktuellen Eintrag prüfen.';
      _changed();
      await refreshQueue(background: true);
      return;
    }
    if (!canRemoveQueue(entry)) return;
    queueMoveBusy = true;
    _queueMovePending = true;
    _queueOrderUnverified = true;
    queueMoveNotice = null;
    _queueVersion++;
    _changed();
    try {
      await repository.removeQueue(
        entryId: entry.id,
        revision: current.revision!,
        requestId: _requestId(),
      );
    } catch (error) {
      if (_disposed) return;
      final unknown = error is! QueueRequestException || error.deliveryUnknown;
      if (unknown) {
        _uncertainQueueRemovals.add(entry.id);
        _uncertainQueueRevision = current.revision;
        queueMoveNotice = 'Entfernen unklar. Spotify prüfen; keine automatische Wiederholung. Dieser Eintrag bleibt für erneutes Entfernen gesperrt.';
      } else {
        queueMoveNotice = _message(
          error,
          'Entfernen wurde abgelehnt. Der aktuelle Stand wird geladen.',
        );
      }
    } finally {
      _queueMovePending = false;
      if (!_disposed) {
        await refreshQueue(background: true);
        if (!_disposed) {
          queueMoveBusy = false;
          _changed();
          _flushChanges();
        }
      }
    }
  }

  /// Uses Flutter's pre-removal drop index and the server's stable entry IDs.
  Future<void> reorderPlan(
    int oldIndex,
    int newIndex, {
    String? expectedEntryId,
    String? expectedRevision,
  }) async {
    if (_disposed) return;
    final current = plan;
    if (current == null) return;
    final staleDrag =
        expectedRevision != null && expectedRevision != current.revision ||
        expectedEntryId != null &&
            (oldIndex < 0 ||
                oldIndex >= current.items.length ||
                current.items[oldIndex].id != expectedEntryId);
    if (staleDrag) {
      planNotice = 'Die Planung wurde während des Ziehens geändert. Bitte erneut verschieben.';
      _changed();
      await refreshPlan(background: true);
      return;
    }
    if (!canReorderPlan(oldIndex, newIndex)) return;
    final destination = newIndex > oldIndex ? newIndex - 1 : newIndex;
    final remaining = [...current.items]..removeAt(oldIndex);
    final beforeId = destination < remaining.length
        ? remaining[destination].id
        : null;
    await _editPlan(
      () => repository.movePlan(
        entryId: current.items[oldIndex].id,
        beforeId: beforeId,
        revision: current.revision,
        requestId: _requestId(),
      ),
    );
  }

  Future<void> movePlan(int index, int direction) async {
    if (!canMovePlan(index, direction)) return;
    final current = plan!;
    final beforeId = direction < 0
        ? current.items[index - 1].id
        : index + 2 < current.items.length
        ? current.items[index + 2].id
        : null;
    await _editPlan(
      () => repository.movePlan(
        entryId: current.items[index].id,
        beforeId: beforeId,
        revision: current.revision,
        requestId: _requestId(),
      ),
    );
  }

  Future<void> removePlan(PlanItem item) async {
    if (!canRemovePlan(item)) return;
    final revision = plan!.revision;
    await _editPlan(
      () => repository.removePlan(
        entryId: item.id,
        revision: revision,
        requestId: _requestId(),
      ),
    );
  }

  Future<void> _editPlan(Future<PlanSnapshot> Function() operation) async {
    planBusy = true;
    planNotice = null;
    _planVersion++;
    _changed();
    try {
      final latest = await operation();
      if (_disposed) return;
      plan = latest;
      planError = null;
    } catch (error) {
      if (_disposed) return;
      planNotice = _message(
        error,
        'Änderung nicht bestätigt. Bitte die Planung prüfen.',
      );
      await refreshPlan(background: true);
    } finally {
      if (!_disposed) {
        planBusy = false;
        _changed();
        _flushChanges();
      }
    }
  }

  Future<void> sendNextPlan() async {
    if (!canSendPlan) return;
    final current = plan!;
    final head = current.items.first;
    _sendingPlanEntryId = head.id;
    final requestId = _requestId();
    planBusy = true;
    planNotice = null;
    _planVersion++;
    _changed();
    try {
      await repository.sendPlan(
        entryId: head.id,
        revision: current.revision,
        requestId: requestId,
      );
      if (_disposed) return;
      planNotice = isSpotify
          ? 'Nächster Titel an Spotify übergeben.'
          : 'Nächster Titel an die Demo-Warteschlange übergeben.';
    } catch (error) {
      if (_disposed) return;
      if (error is! QueueRequestException || error.deliveryUnknown) {
        _uncertainPlanEntries.add(head.id);
        planNotice = 'Übertragung unklar. Spotify prüfen; keine erneute Übergabe. Bis zu einer neuen Verbindung bleibt dieser Eintrag gesperrt.';
      } else {
        planNotice = error.message;
      }
    } finally {
      if (!_disposed) {
        await Future.wait([
          refreshPlan(background: true),
          refreshQueue(background: true),
        ]);
        if (!_disposed) {
          _sendingPlanEntryId = null;
          planBusy = false;
          _changed();
          _flushChanges();
        }
      }
    }
  }

  void _flushChanges() {
    if (_refreshAgain) {
      _refreshAgain = false;
      _queueChanged();
    }
  }

  static String _requestId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  void _queueChanged() {
    if (_disposed) return;
    // An event may start a new evening; an older in-flight read must not restore it.
    _historyVersion++;
    if (submitting || planBusy || queueMoveBusy || libraryBusy) {
      _refreshAgain = true;
      return;
    }
    // Coalesce bursts without polling or blocking track selection.
    _refreshTimer ??= Timer(const Duration(milliseconds: 250), () {
      _refreshTimer = null;
      unawaited(
        Future.wait([
          refreshQueue(background: true),
          refreshPlan(background: true),
          refreshHistory(background: true),
          refreshLibrary(background: true),
        ]),
      );
    });
  }

  Future<void> add(Track track) async {
    if (!canAdd(track)) return;
    _addInFlight = true;
    final requestId = _requestId();
    final planned = planningMode;
    final delivery = QueueDelivery(track, requestId, planned: planned);
    deliveries.insert(0, delivery);
    _changed();
    try {
      if (planned) {
        await repository.addPlan(track, requestId: requestId);
        if (_disposed) return;
        delivery.status = DeliveryStatus.confirmed;
        delivery.message = 'In der Event-Q-Planung gespeichert; noch nicht an Spotify gesendet.';
        _planVersion++;
        await refreshPlan(background: true);
        return;
      }
      final item = await repository.add(track, requestId: requestId);
      if (_disposed) return;
      delivery.status = DeliveryStatus.confirmed;
      delivery.message = 'Von der API bestätigt.';
      _queueVersion++; // Older reads cannot erase a newly acknowledged wish.
      final current = snapshot!;
      if (!isNativeQueue) {
        snapshot = QueueSnapshot(
          mode: current.mode,
          preventConsecutiveDuplicates: current.preventConsecutiveDuplicates,
          revision: current.revision,
          capabilities: current.capabilities,
          currentlyPlaying: current.currentlyPlaying,
          items: [...current.items.where((entry) => entry.id != item.id), item],
        );
      }
      // A read after the acknowledgement incorporates other clients' requests.
      // A failed read must never turn an acknowledged write into a retry.
      await refreshQueue(background: true);
    } catch (error) {
      if (_disposed) return;
      final unknown = error is! QueueRequestException || error.deliveryUnknown;
      delivery.status =
          error is QueueRequestException &&
              error.code == 'CONSECUTIVE_DUPLICATE'
          ? DeliveryStatus.blocked
          : unknown
          ? DeliveryStatus.unknown
          : DeliveryStatus.failed;
      delivery.message = _message(error, 'Übertragung unklar.');
    } finally {
      _addInFlight = false;
      if (!_disposed) {
        _changed();
        if (_refreshAgain) {
          _refreshAgain = false;
          _queueChanged();
        }
      }
    }
  }

  static String _message(Object error, String fallback) =>
      error is QueueRequestException ? error.message : fallback;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _refreshTimer?.cancel();
    unawaited(_updates?.cancel());
    super.dispose();
  }
}

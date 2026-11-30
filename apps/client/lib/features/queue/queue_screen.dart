import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../data/queue_repository.dart';
import '../../domain/track.dart';
import '../../domain/playlist.dart';
import 'playlist_browser.dart';
import 'playlist_library_panel.dart';
import 'queue_controller.dart';
import 'playback_controller.dart';
import 'played_history_badge.dart';
import 'queued_track_badge.dart';

const _accent = Color(0xFF70E5BC);
const _muted = Color(0xFFB3B3B3);
const _panel = Color(0xFF121212);

class QueueScreen extends StatefulWidget {
  const QueueScreen({
    super.key,
    required this.repository,
    this.externalLauncher,
  });
  final QueueRepository repository;
  final Future<bool> Function(Uri)? externalLauncher;
  @override
  State<QueueScreen> createState() => _QueueScreenState();
}

class _QueueScreenState extends State<QueueScreen> {
  late final QueueController _controller;
  late final PlaybackController _playback;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  final _queueAnchor = GlobalKey();
  final _scroll = ScrollController();
  final _playlistScroll = ScrollController();
  final _queueScroll = ScrollController();
  final _nativeQueueScroll = ScrollController();
  final _planScroll = ScrollController();
  final _mobileScroll = ScrollController();
  String? _draggedPlanEntryId;
  String? _draggedPlanRevision;
  String? _draggedQueueEntryId;
  String? _draggedQueueRevision;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _controller = QueueController(widget.repository);
    _playback = PlaybackController(widget.repository);
    unawaited(_playback.initialize());
    unawaited(_controller.initialize());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    _playlistScroll.dispose();
    _queueScroll.dispose();
    _nativeQueueScroll.dispose();
    _planScroll.dispose();
    _mobileScroll.dispose();
    _controller.dispose();
    _playback.dispose();
    super.dispose();
  }

  void _searchChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(_controller.search(value)),
    );
  }

  void _home() {
    _debounce?.cancel();
    _search.clear();
    _searchFocus.unfocus();
    _controller.closePlaylist();
    unawaited(_controller.search(''));
    final scroll = _scroll.hasClients ? _scroll : _mobileScroll;
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void _openLibraryView(VoidCallback showView) {
    _debounce?.cancel();
    _searchFocus.unfocus();
    showView();
    final scroll = _scroll.hasClients ? _scroll : _mobileScroll;
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void _showPlaylistSearch() =>
      _openLibraryView(_controller.showPlaylistSearch);
  void _showLibraryManager() =>
      _openLibraryView(_controller.showLibraryManager);

  void _showHostInfo() {
    final endpoint = Uri.parse(widget.repository.endpoint);
    final host = endpoint.host.toLowerCase();
    if (host != '127.0.0.1' && host != 'localhost' && host != '::1') {
      unawaited(
        showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Einrichtung am Wiedergaberechner'),
            content: const SingleChildScrollView(
              child: Text(
                'Einstellungen, Spotify-Anmeldung, Passwortschutz und WLAN-Zugang '
                'verwaltet der Veranstalter direkt am Windows-Wiedergaberechner. '
                'Öffne dort Event-Q und die Einrichtung.',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Verstanden'),
              ),
            ],
          ),
        ),
      );
      return;
    }
    unawaited(_openUrl(endpoint.resolve('/organizer'), sameWindow: true));
  }

  void _showConnectionInfo() => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Über diese Demo'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _controller.isSpotify
                ? 'Spotify liefert Titel und Warteschlange. Titelklicks reihen nur ein; bei unterstützter Desktop-Anbindung sind auch Verschieben und Entfernen möglich. Die Musik läuft im Spotify-Client.'
                : 'Die Titel sind Beispieldaten. Diese Demo spielt keine Musik. Musikwünsche werden in der gemeinsamen lokalen API gespeichert.',
          ),
          const SizedBox(height: 16),
          const Text(
            'Verbindung',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          SelectableText(widget.repository.endpoint),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Schließen'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _controller,
    builder: (context, _) => LayoutBuilder(
      builder: (context, constraints) {
        final libraryVisible = constraints.maxWidth >= 1100;
        final columns = constraints.maxWidth >= 800;
        return Scaffold(
          backgroundColor: Colors.black,
          body: SafeArea(
            child: Column(
              children: [
                _header(constraints.maxWidth),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                    child: columns
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (libraryVisible) ...[
                                SizedBox(width: 246, child: _sidebar()),
                                const SizedBox(width: 8),
                              ],
                              Expanded(
                                child: _scrollPanel(
                                  _scroll,
                                  _musicPanel(includeLibrary: true),
                                ),
                              ),
                              const SizedBox(width: 8),
                              SizedBox(
                                width: libraryVisible ? 320 : 290,
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: _panel,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Column(
                                    children: [
                                      _queueHeader(),
                                      Expanded(
                                        child: _scrollPanel(
                                          _queueScroll,
                                          _queuePanel(),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          )
                        : SingleChildScrollView(
                            controller: _mobileScroll,
                            child: Column(
                              children: [
                                Container(
                                  decoration: BoxDecoration(
                                    color: _panel,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: _musicPanel(),
                                ),
                                const SizedBox(height: 8),
                                Container(
                                  decoration: BoxDecoration(
                                    color: _panel,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Column(
                                    children: [_queueHeader(), _queuePanel()],
                                  ),
                                ),
                              ],
                            ),
                          ),
                  ),
                ),
                _nowPlaying(constraints.maxWidth),
              ],
            ),
          ),
        );
      },
    ),
  );

  Widget _scrollPanel(ScrollController controller, Widget child) => ClipRRect(
    borderRadius: BorderRadius.circular(8),
    child: ColoredBox(
      color: _panel,
      child: Scrollbar(
        controller: controller,
        thumbVisibility: false,
        child: SingleChildScrollView(
          controller: controller,
          primary: false,
          child: child,
        ),
      ),
    ),
  );

  Widget _queueHeader() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 10, 8, 8),
    child: Row(
      children: [
        const Expanded(
          child: Text(
            'Warteschlange',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
          ),
        ),
        IconButton(
          key: const Key('refresh-queue'),
          tooltip: 'Warteschlange neu laden',
          onPressed: _controller.refreshing || _controller.submitting
              ? null
              : _controller.queueMoveBusy
              ? null
              : () => unawaited(_controller.refreshQueue()),
          icon: const Icon(Icons.refresh, size: 20),
        ),
      ],
    ),
  );

  Widget _header(double width) {
    final compact = width < 700;
    final home = IconButton.filled(
      key: const Key('library-home'),
      tooltip: 'Startseite und Bibliothek',
      style: IconButton.styleFrom(backgroundColor: const Color(0xFF202020)),
      onPressed: _home,
      icon: const Icon(Icons.home_outlined, size: 25, color: Colors.white),
    );
    final brand = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.queue_music, color: _accent, size: 27),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            'Event-Q',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 18 : 22,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.8,
            ),
          ),
        ),
      ],
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
      child: compact
          ? Column(
              children: [
                Row(
                  children: [
                    Expanded(child: brand),
                    home,
                    IconButton(
                      onPressed: _showHostInfo,
                      tooltip: 'Spotify-Einrichtung',
                      icon: const Icon(Icons.settings_outlined),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _searchField(),
              ],
            )
          : Row(
              children: [
                SizedBox(width: width >= 1100 ? 230 : 160, child: brand),
                home,
                const SizedBox(width: 8),
                Expanded(child: _searchField()),
                const SizedBox(width: 16),
                IconButton(
                  onPressed: _showConnectionInfo,
                  tooltip: 'Über diese Demo',
                  icon: const Icon(Icons.info_outline, size: 22),
                ),
                IconButton(
                  onPressed: _showHostInfo,
                  tooltip: 'Spotify-Einrichtung',
                  icon: const Icon(Icons.settings_outlined, size: 22),
                ),
              ],
            ),
    );
  }

  Widget _searchField() => TextField(
    key: const Key('track-search'),
    controller: _search,
    focusNode: _searchFocus,
    maxLength: 100,
    onChanged: _searchChanged,
    onSubmitted: (value) {
      _debounce?.cancel();
      unawaited(_controller.search(value));
    },
    decoration: InputDecoration(
      labelText: 'Titel oder Interpret suchen',
      counterText: '',
      prefixIcon: const Icon(Icons.search, color: _muted, size: 24),
      suffixIcon: ValueListenableBuilder<TextEditingValue>(
        valueListenable: _search,
        builder: (context, value, _) => value.text.isEmpty
            ? const SizedBox.shrink()
            : IconButton(
                key: const Key('clear-search'),
                tooltip: 'Suche leeren',
                onPressed: () {
                  _search.clear();
                  _searchChanged('');
                },
                icon: const Icon(Icons.close, size: 20),
              ),
      ),
      filled: true,
      fillColor: const Color(0xFF222222),
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(28),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(28),
        borderSide: const BorderSide(color: Color(0xFF303030)),
      ),
    ),
  );

  Widget _sidebar() => Container(
    decoration: BoxDecoration(
      color: _panel,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 6, 2),
          child: Row(
            children: [
              const Icon(Icons.library_music_outlined, size: 21, color: _muted),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'Deine Bibliothek',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                ),
              ),
              IconButton(
                tooltip: 'Playlists neu laden',
                onPressed: _controller.loadingPlaylists
                    ? null
                    : () => unawaited(_controller.loadPlaylists()),
                icon: const Icon(Icons.refresh, size: 19),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: _badge('Playlists', Icons.library_music_outlined),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextButton.icon(
                key: const Key('sidebar-playlist-search'),
                onPressed: _showPlaylistSearch,
                icon: const Icon(Icons.search, size: 18),
                label: const Text('Playlists suchen'),
              ),
              TextButton.icon(
                key: const Key('sidebar-library-manager'),
                onPressed: _showLibraryManager,
                icon: const Icon(Icons.tune, size: 18),
                label: const Text('Playlists verwalten'),
              ),
            ],
          ),
        ),
        Expanded(
          child: Scrollbar(
            controller: _playlistScroll,
            child: SingleChildScrollView(
              controller: _playlistScroll,
              primary: false,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: PlaylistBrowser(
                controller: _controller,
                onSelected: _selectPlaylist,
                onSearchPlaylists: _showPlaylistSearch,
                onManagePlaylists: _showLibraryManager,
                library: true,
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              const Icon(Icons.shield_outlined, color: _accent, size: 16),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Titelklick reiht nur ein',
                  style: TextStyle(color: _muted, fontSize: 10),
                ),
              ),
              IconButton(
                tooltip: 'Verbindungsdetails',
                onPressed: _showConnectionInfo,
                icon: const Icon(Icons.info_outline, size: 18),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  void _showSongRadio(Track track) {
    _debounce?.cancel();
    _searchFocus.unfocus();
    unawaited(_controller.openRadio(track));
    final scroll = _scroll.hasClients ? _scroll : _mobileScroll;
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void _selectPlaylist(PlaylistSummary playlist) {
    _debounce?.cancel();
    _search.clear();
    _searchFocus.unfocus();
    unawaited(_controller.openPlaylist(playlist));
    final scroll = _scroll.hasClients ? _scroll : _mobileScroll;
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  Widget _musicPanel({bool includeLibrary = true}) {
    final state = _controller;
    if (state.libraryView != LibraryView.none) {
      return PlaylistLibraryPanel(controller: state, onOpen: _selectPlaylist);
    }
    final selected = state.selectedPlaylist;
    final radio = state.selectedRadioSeed;
    final searching = _search.text.trim().isNotEmpty;
    final tracks = radio != null
        ? state.radioTracks
        : selected == null
        ? state.results
        : state.playlistTracks;
    final loading = radio != null
        ? state.loadingRadio
        : selected == null
        ? state.searching
        : state.loadingPlaylistTracks;
    final loadError = radio != null
        ? state.radioError
        : selected == null
        ? state.searchError
        : state.playlistTracksError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (radio != null)
          _radioHeader(radio, state.radioPage)
        else if (selected != null)
          _playlistHeader(selected)
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    _badge(
                      searching ? 'Titel' : 'Alle',
                      Icons.music_note_outlined,
                    ),
                    _badge(
                      state.isSpotify ? 'Spotify' : 'Lokale Demo',
                      state.isSpotify ? Icons.link : Icons.science_outlined,
                    ),
                    if (!state.isSpotify)
                      _badge('Ohne Spotify', Icons.music_off_outlined),
                  ],
                ),
                if (includeLibrary && !searching) ...[
                  const SizedBox(height: 16),
                  PlaylistBrowser(
                    controller: state,
                    onSelected: _selectPlaylist,
                    onSearchPlaylists: _showPlaylistSearch,
                    onManagePlaylists: _showLibraryManager,
                  ),
                ],
                const SizedBox(height: 24),
                Text(
                  searching ? 'Suchergebnisse' : 'Titel für deine Wunschliste',
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Ein Titelklick fügt nur hinzu. Er startet keine Wiedergabe.',
                  style: TextStyle(color: _muted, fontSize: 12),
                ),
              ],
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (radio != null) ...[
                TextButton.icon(
                  key: const Key('close-radio'),
                  onPressed: () {
                    state.closeRadio();
                    final scroll = _scroll.hasClients ? _scroll : _mobileScroll;
                    if (scroll.hasClients) scroll.jumpTo(0);
                  },
                  icon: const Icon(Icons.arrow_back, size: 18),
                  label: Text(selected == null ? 'Zur Suche' : 'Zur Playlist'),
                ),
                const SizedBox(height: 10),
              ] else if (selected != null) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton.icon(
                      key: const Key('close-playlist'),
                      onPressed: _home,
                      icon: const Icon(Icons.arrow_back, size: 18),
                      label: const Text('Zur Suche'),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
              if (_controller.isSpotify)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: const Icon(Icons.queue_music, size: 28, semanticLabel: 'Musikdienst'),
                ),
              if (state.deliveries.isNotEmpty &&
                  [
                    DeliveryStatus.blocked,
                    DeliveryStatus.failed,
                    DeliveryStatus.unknown,
                  ].contains(state.deliveries.first.status))
                Container(
                  key: const Key('latest-request-notice'),
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF332A1A),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${state.deliveries.first.track.title}: ${state.deliveries.first.message}',
                    style: const TextStyle(
                      color: Color(0xFFFFD180),
                      fontSize: 12,
                    ),
                  ),
                ),
              if (loading) const LinearProgressIndicator(color: _accent),
              if (loadError case final String message)
                _error(
                  message,
                  onRetry: () => unawaited(
                    radio != null
                        ? state.loadRadio()
                        : selected == null
                        ? state.search(_search.text)
                        : state.loadPlaylistTracks(),
                  ),
                ),
              if (!loading && loadError == null && tracks.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 30,
                    horizontal: 4,
                  ),
                  child: Text(
                    radio != null
                        ? 'Für dieses Song-Radio sind keine Titel verfügbar.'
                        : state.isSpotify && !searching && selected == null
                        ? 'Wähle eine Playlist oder suche nach einem Titel.'
                        : 'Keine Titel gefunden. Probiere einen anderen Suchbegriff.',
                    style: const TextStyle(color: _muted, fontSize: 13),
                  ),
                ),
              if (tracks.isNotEmpty) ...[
                LayoutBuilder(
                  builder: (context, constraints) => Padding(
                    padding: const EdgeInsets.fromLTRB(8, 8, 8, 10),
                    child: Row(
                      children: [
                        const SizedBox(
                          width: 29,
                          child: Text(
                            '#',
                            style: TextStyle(color: _muted, fontSize: 12),
                          ),
                        ),
                        const Expanded(
                          child: Text(
                            'Titel / Interpret',
                            style: TextStyle(color: _muted, fontSize: 12),
                          ),
                        ),
                        if (constraints.maxWidth >= 650)
                          const SizedBox(
                            width: 156,
                            child: Text(
                              'Album',
                              style: TextStyle(color: _muted, fontSize: 12),
                            ),
                          ),
                        const Icon(Icons.schedule, size: 16, color: _muted),
                        const SizedBox(width: 93),
                      ],
                    ),
                  ),
                ),
                const Divider(height: 1, color: Color(0xFF303030)),
                const SizedBox(height: 6),
                for (var index = 0; index < tracks.length; index++)
                  _trackRow(tracks[index], index: index),
              ],
              if (radio != null && state.nextRadioOffset != null)
                TextButton(
                  key: const Key('more-radio-tracks'),
                  onPressed: loading
                      ? null
                      : () => unawaited(state.loadRadio(more: true)),
                  child: const Text('Mehr Radio-Titel laden'),
                ),
              if (radio == null &&
                  selected != null &&
                  state.nextPlaylistTracksOffset != null)
                TextButton(
                  key: const Key('more-playlist-tracks'),
                  onPressed: loading
                      ? null
                      : () => unawaited(state.loadPlaylistTracks(more: true)),
                  child: const Text('Mehr Titel laden'),
                ),
              if (state.deliveries.isNotEmpty) ...[
                const SizedBox(height: 24),
                const Text(
                  'Deine Anfragen',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                for (final delivery in state.deliveries) _delivery(delivery),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _radioHeader(Track seed, RadioPage? radio) => Container(
    key: const Key('song-radio-header'),
    width: double.infinity,
    padding: const EdgeInsets.all(20),
    decoration: const BoxDecoration(
      gradient: LinearGradient(colors: [Color(0xFF3C5A4E), Color(0xFF1D2A25)]),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (radio?.imageUrl != null)
          ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: Image.network(
              radio!.imageUrl!,
              width: 88,
              height: 88,
              fit: BoxFit.cover,
              errorBuilder: (context, error, stackTrace) => _cover(seed, 88),
            ),
          )
        else
          _cover(seed, 88),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'SONG-RADIO',
                style: TextStyle(
                  fontSize: 11,
                  color: _muted,
                  letterSpacing: 1.2,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                radio?.title ?? 'Song-Radio',
                style: const TextStyle(
                  fontSize: 27,
                  fontWeight: FontWeight.w800,
                  height: 1.1,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Ausgangstitel: ${seed.title} · ${seed.artist}',
                style: const TextStyle(color: _muted, fontSize: 12),
              ),
              const SizedBox(height: 8),
              const Text(
                'Ein Titelklick reiht nur ein. Die Wiedergabe läuft unverändert weiter.',
                style: TextStyle(color: _muted, fontSize: 11),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _playlistHeader(PlaylistSummary playlist) => LayoutBuilder(
    builder: (context, constraints) {
      final small = constraints.maxWidth < 470;
      final cover = PlaylistCover(playlist: playlist, size: small ? 90 : 144);
      final description = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'PLAYLIST',
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 9),
          Text(
            playlist.name,
            style: TextStyle(
              fontSize: small ? 28 : 42,
              fontWeight: FontWeight.w900,
              height: 1.05,
              letterSpacing: -1,
            ),
          ),
          const SizedBox(height: 14),
          Text(
            [
              if (playlist.owner.isNotEmpty) playlist.owner,
              if (playlist.trackCount != null) '${playlist.trackCount} Titel',
            ].join(' · '),
            style: const TextStyle(color: Color(0xFFE0E7E3), fontSize: 12),
          ),
        ],
      );
      return Container(
        width: double.infinity,
        padding: EdgeInsets.all(small ? 18 : 24),
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF3C5A4E), Color(0xFF1D2A25)],
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            cover,
            SizedBox(width: small ? 14 : 22),
            Expanded(child: description),
          ],
        ),
      );
    },
  );

  Widget _trackRow(Track track, {int? index}) => LayoutBuilder(
    builder: (context, constraints) => Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Material(
        key: ValueKey('track-row-${track.id}'),
        color: _trackBackground(track),
        borderRadius: BorderRadius.circular(4),
        child: InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: _controller.canAdd(track)
              ? () => unawaited(_controller.add(track))
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: Row(
              children: [
                SizedBox(
                  width: 26,
                  child: Text(
                    index == null ? '' : '${index + 1}',
                    style: const TextStyle(color: _muted, fontSize: 12),
                  ),
                ),
                _cover(track, constraints.maxWidth < 380 ? 36 : 42),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: _controller.lastPlayedAt(track) != null
                              ? const Color(0xFFC6E4D1)
                              : null,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: _muted, fontSize: 11),
                      ),
                      _trackStatusBadges(track),
                    ],
                  ),
                ),
                if (constraints.maxWidth >= 650) ...[
                  const SizedBox(width: 16),
                  SizedBox(
                    width: 140,
                    child: Text(
                      track.album ?? '—',
                      textAlign: TextAlign.left,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: _muted, fontSize: 11),
                    ),
                  ),
                ],
                if (constraints.maxWidth >= 440) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 40,
                    child: Text(
                      track.duration,
                      style: const TextStyle(color: _muted, fontSize: 12),
                    ),
                  ),
                ],
                if (_controller.isSpotify || track.spotifyUrl != null)
                  IconButton(
                    tooltip: 'Titeldetails',
                    onPressed: () => _trackDetails(track),
                    icon: const Icon(Icons.more_horiz, size: 20),
                  ),
                IconButton(
                  key: Key('add-${track.id}'),
                  tooltip: _controller.planningMode
                      ? '${track.title} zur Planungsliste hinzufügen'
                      : '${track.title} zur Warteschlange hinzufügen',
                  onPressed: _controller.canAdd(track)
                      ? () => unawaited(_controller.add(track))
                      : null,
                  icon: const Icon(Icons.add_circle_outline, size: 23),
                  color: _accent,
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _planningPanel() {
    final state = _controller;
    final renderedPlan = state.plan;
    final items = renderedPlan?.items ?? <PlanItem>[];
    return Column(
      key: const Key('planning-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Event-Q-Planung',
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 4),
        const Text(
          'Noch nicht an Spotify gesendet',
          style: TextStyle(color: _muted, fontSize: 11),
        ),
        Material(
          color: Colors.transparent,
          child: CheckboxListTile(
            key: const Key('planning-mode'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: state.planningMode,
            onChanged:
                !state.planningAvailable || state.submitting || state.planBusy
                ? null
                : (value) => state.setPlanningMode(value ?? false),
            title: const Text(
              'Erst planen',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              state.planningMode
                  ? 'Titelklicks landen zum Umsortieren hier.'
                  : 'Titelklicks reihen sofort ein.',
              style: const TextStyle(color: _muted, fontSize: 11),
            ),
          ),
        ),
        if (state.planError case final String message)
          _error(message, onRetry: () => unawaited(state.refreshPlan())),
        if (state.refreshingPlan || state.planBusy)
          const LinearProgressIndicator(color: _accent),
        if (state.planningMode || items.isNotEmpty) ...[
          Text(
            state.isSpotify
                ? 'Sortieren, dann bewusst an Spotify übergeben.'
                : 'Demo-Planung: sortieren und einzeln übergeben.',
            style: const TextStyle(color: _muted, fontSize: 11, height: 1.4),
          ),
          const SizedBox(height: 10),
          if (items.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Text(
                'Noch keine Titel geplant.',
                style: TextStyle(color: _muted, fontSize: 12),
              ),
            ),
          if (items.isNotEmpty)
            SizedBox(
              height: (items.length * 116).clamp(116, 360).toDouble(),
              child: Scrollbar(
                controller: _planScroll,
                child: ReorderableListView.builder(
                  key: const Key('reorder-plan'),
                  primary: false,
                  scrollController: _planScroll,
                  shrinkWrap: false,
                  autoScrollerVelocityScalar: 24,
                  buildDefaultDragHandles: false,
                  itemCount: items.length,
                  onReorderStart: (index) {
                    final plan = renderedPlan;
                    if (plan == null || index >= plan.items.length) return;
                    _draggedPlanEntryId = plan.items[index].id;
                    _draggedPlanRevision = plan.revision;
                  },
                  onReorderItem: (oldIndex, finalIndex) {
                    // Flutter 3.50 supplies the post-removal target index.
                    // The shared controller accepts legacy pre-removal indices.
                    final newIndex = finalIndex > oldIndex
                        ? finalIndex + 1
                        : finalIndex;
                    final entryId = _draggedPlanEntryId;
                    final revision = _draggedPlanRevision;
                    _draggedPlanEntryId = null;
                    _draggedPlanRevision = null;
                    if (entryId == null || revision == null) return;
                    unawaited(
                      _controller.reorderPlan(
                        oldIndex,
                        newIndex,
                        expectedEntryId: entryId,
                        expectedRevision: revision,
                      ),
                    );
                  },
                  proxyDecorator: (child, index, animation) => Material(
                    color: const Color(0xFF263C30),
                    elevation: 8,
                    borderRadius: BorderRadius.circular(5),
                    child: child,
                  ),
                  itemBuilder: (context, index) =>
                      _plannedRow(items[index], index),
                ),
              ),
            ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              key: const Key('send-next-plan'),
              onPressed: state.canSendPlan
                  ? () => unawaited(state.sendNextPlan())
                  : null,
              icon: const Icon(Icons.playlist_add, size: 18),
              label: const Text('Nächsten Titel senden'),
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Nur für diese Sitzung: Neustart oder erneute Anmeldung leert die Planung.',
            style: TextStyle(color: _muted, fontSize: 10, height: 1.4),
          ),
        ],
        if (state.planNotice case final String message)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Semantics(
              liveRegion: true,
              child: Text(
                message,
                key: const Key('plan-notice'),
                style: const TextStyle(
                  color: Color(0xFFFFD180),
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _plannedRow(PlanItem entry, int index) {
    final track = entry.item.track;
    return Container(
      key: ValueKey('plan-${entry.id}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(8, 8, 0, 0),
      decoration: BoxDecoration(
        color: _trackBackground(track, fallback: const Color(0xFF1D1D1D)),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 18,
                child: Text(
                  '${index + 1}',
                  style: const TextStyle(color: _muted, fontSize: 11),
                ),
              ),
              _cover(track, 36),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      track.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 10, color: _muted),
                    ),
                    _trackStatusBadges(track),
                  ],
                ),
              ),
              ReorderableDragStartListener(
                key: ValueKey('plan-drag-${entry.id}'),
                index: index,
                enabled: _controller.canDragPlan(index),
                child: Semantics(
                  label: '${track.title} in der Planung verschieben',
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Icon(
                      Icons.drag_handle,
                      size: 21,
                      color: _controller.canDragPlan(index)
                          ? _muted
                          : const Color(0xFF555555),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (!entry.pending)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                entry.status == 'sending' ? 'Wird an Spotify übergeben …' : 'Übertragung unklar. Nicht erneut senden; Spotify prüfen.',
                style: const TextStyle(color: Color(0xFFFFD180), fontSize: 11),
              ),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              IconButton(
                key: ValueKey('plan-up-${entry.id}'),
                tooltip: '${track.title} nach oben verschieben',
                onPressed: _controller.canMovePlan(index, -1)
                    ? () => unawaited(_controller.movePlan(index, -1))
                    : null,
                icon: const Icon(Icons.arrow_upward, size: 17),
              ),
              IconButton(
                key: ValueKey('plan-down-${entry.id}'),
                tooltip: '${track.title} nach unten verschieben',
                onPressed: _controller.canMovePlan(index, 1)
                    ? () => unawaited(_controller.movePlan(index, 1))
                    : null,
                icon: const Icon(Icons.arrow_downward, size: 17),
              ),
              IconButton(
                key: ValueKey('plan-remove-${entry.id}'),
                tooltip: '${track.title} aus der Planung entfernen',
                onPressed: _controller.canRemovePlan(entry)
                    ? () => unawaited(_controller.removePlan(entry))
                    : null,
                icon: const Icon(Icons.close, size: 17),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Color _trackBackground(Track track, {Color fallback = Colors.transparent}) {
    final played = _controller.lastPlayedAt(track) != null;
    if (_controller.queuePresence(track).hasKnownPresence) {
      return played ? const Color(0xFF2C4337) : const Color(0xFF30363D);
    }
    return played ? const Color(0xFF17291F) : fallback;
  }

  Widget _trackStatusBadges(Track track) {
    final lastPlayed = _controller.lastPlayedAt(track);
    final presence = _controller.queuePresence(track);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (lastPlayed != null)
          PlayedHistoryBadge(
            key: ValueKey('played-${track.id}'),
            lastPlayedAt: lastPlayed,
            trackTitle: track.title,
            playCount: _controller.playCount(track) ?? 1,
            countIsMinimum: _controller.countIsMinimum(track),
          ),
        if (presence.hasActivity)
          QueuedTrackBadge(
            key: ValueKey('queued-${track.id}'),
            presence: presence,
            trackTitle: track.title,
          ),
      ],
    );
  }

  Widget _historyPanel() {
    final state = _controller;
    final history = state.history;
    return Column(
      key: const Key('evening-history'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          history?.available == true
              ? 'Abendverlauf seit ${historyDateTime(history!.startedAt!)}'
              : 'Abendverlauf',
          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13),
        ),
        const SizedBox(height: 6),
        const Text(
          'Erfasst, solange Event-Q geöffnet ist.',
          style: TextStyle(color: _muted, fontSize: 11, height: 1.4),
        ),
        if (history?.available == true) ...[
          const SizedBox(height: 6),
          Text(
            '${history!.items.length} Titel als gespielt erkannt',
            style: const TextStyle(color: _muted, fontSize: 11),
          ),
        ],
        if (state.historyError case final String message) ...[
          _error(
            'Abendverlauf unvollständig: $message',
            onRetry: () => unawaited(state.refreshHistory()),
          ),
          const Text(
            'Fehlende Markierungen bedeuten nicht sicher, dass ein Titel ungespielt ist.',
            style: TextStyle(
              color: Color(0xFFFFD180),
              fontSize: 11,
              height: 1.4,
            ),
          ),
        ],
      ],
    );
  }

  Widget _queuePanel() {
    final state = _controller;
    final snapshot = state.snapshot;
    final queue = snapshot?.items ?? <QueueItem>[];
    return Padding(
      key: _queueAnchor,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!state.isNativeQueue) ...[
            _planningPanel(),
            const Divider(height: 28, color: Color(0xFF303030)),
          ] else ...[
            const Text(
              'Native Warteschlange',
              key: Key('native-queue-label'),
              style: TextStyle(color: Color(0xFFFFD180), fontSize: 11),
            ),
            const SizedBox(height: 8),
          ],
          Text(
            state.isSpotify ? 'Als Nächstes · Spotify' : 'Als Nächstes · Demo',
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 8),
          if (snapshot != null)
            Text(
              '${queue.length} Titel in der Warteschlange',
              key: const Key('queue-count'),
              style: const TextStyle(color: _muted, fontSize: 11),
            ),
          const SizedBox(height: 10),
          if (state.isNativeQueue)
            Text(
              snapshot?.capabilities.reorder == true
                  ? 'Eine Spotify-Warteschlange. Am Griff ziehen, um Titel zu verschieben.'
                  : 'Spotify-Warteschlange. Verschieben ist derzeit nicht verfügbar.',
              style: const TextStyle(color: _muted, fontSize: 10, height: 1.4),
            )
          else if (state.isSpotify)
            const Text(
              'Bereits an Spotify gesendet; hier nicht verschiebbar.',
              style: TextStyle(color: _muted, fontSize: 10, height: 1.4),
            ),
          if (snapshot?.preventConsecutiveDuplicates == true)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Gleiche Titel direkt hintereinander sind gesperrt.',
                key: Key('duplicate-guard-hint'),
                style: TextStyle(color: _muted, fontSize: 10, height: 1.4),
              ),
            ),
          const SizedBox(height: 12),
          if (state.refreshing || state.queueMoveBusy)
            const LinearProgressIndicator(color: _accent),
          if (state.queueMoveNotice case final String message)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  message,
                  key: const Key('queue-move-notice'),
                  style: const TextStyle(
                    color: Color(0xFFFFD180),
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          if (state.queueError case final String message) ...[
            _error(message, onRetry: () => unawaited(state.refreshQueue())),
            if (snapshot != null)
              const Text(
                'Letzter bestätigter Stand · möglicherweise veraltet',
                style: TextStyle(color: _muted, fontSize: 11),
              ),
          ],
          if (snapshot != null && queue.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Text(
                'Noch keine Wünsche. Füge den ersten Titel hinzu.',
                style: TextStyle(color: _muted, fontSize: 12),
              ),
            ),
          if (state.isNativeQueue && snapshot?.capabilities.reorder == true)
            SizedBox(
              height: (queue.length * 86).clamp(86, 480).toDouble(),
              child: Scrollbar(
                controller: _nativeQueueScroll,
                child: ReorderableListView.builder(
                  key: const Key('reorder-spotify-queue'),
                  primary: false,
                  scrollController: _nativeQueueScroll,
                  autoScrollerVelocityScalar: 24,
                  buildDefaultDragHandles: false,
                  itemCount: queue.length,
                  onReorderStart: (index) {
                    if (snapshot == null || index >= snapshot.items.length) {
                      return;
                    }
                    _draggedQueueEntryId = snapshot.items[index].id;
                    _draggedQueueRevision = snapshot.revision;
                  },
                  onReorderItem: (oldIndex, finalIndex) {
                    final newIndex = finalIndex > oldIndex
                        ? finalIndex + 1
                        : finalIndex;
                    final entryId = _draggedQueueEntryId;
                    final revision = _draggedQueueRevision;
                    _draggedQueueEntryId = null;
                    _draggedQueueRevision = null;
                    if (entryId == null || revision == null) return;
                    unawaited(
                      _controller.reorderQueue(
                        oldIndex,
                        newIndex,
                        expectedEntryId: entryId,
                        expectedRevision: revision,
                      ),
                    );
                  },
                  proxyDecorator: (child, index, animation) => Material(
                    color: const Color(0xFF263C30),
                    elevation: 8,
                    borderRadius: BorderRadius.circular(5),
                    child: child,
                  ),
                  itemBuilder: (context, index) => _queueRow(
                    queue[index],
                    index,
                    revision: snapshot?.revision,
                  ),
                ),
              ),
            )
          else
            for (var index = 0; index < queue.length; index++)
              _queueRow(queue[index], index, revision: snapshot?.revision),
          const Divider(height: 28, color: Color(0xFF303030)),
          _historyPanel(),
          const SizedBox(height: 16),
          _badge(
            state.queueError == null && snapshot != null
                ? 'API verbunden'
                : 'API nicht verbunden',
            state.queueError == null && snapshot != null
                ? Icons.link
                : Icons.link_off,
          ),
          const SizedBox(height: 12),
          Text(
            state.isNativeQueue
                ? 'Warteschlange verwalten. Keine Wiedergabesteuerung im Gastbereich.'
                : 'Nur hinzufügen. Keine Wiedergabesteuerung im Gastbereich.',
            style: const TextStyle(color: _muted, fontSize: 10, height: 1.4),
          ),
        ],
      ),
    );
  }

  Widget _queueRow(QueueItem entry, int index, {String? revision}) => Container(
    key: ValueKey('queue-${entry.id}'),
    margin: const EdgeInsets.only(bottom: 4),
    padding: const EdgeInsets.all(6),
    decoration: BoxDecoration(
      color: _trackBackground(entry.track),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Row(
      children: [
        if (_controller.isNativeQueue &&
            _controller.snapshot?.capabilities.reorder == true)
          ReorderableDragStartListener(
            key: ValueKey('queue-drag-${entry.id}'),
            index: index,
            enabled: _controller.canDragQueue(index),
            child: Semantics(
              label: '${entry.track.title} in Spotify verschieben',
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 14,
                ),
                child: Icon(
                  Icons.drag_indicator,
                  size: 18,
                  color: _controller.canDragQueue(index)
                      ? _muted
                      : const Color(0xFF555555),
                ),
              ),
            ),
          ),
        _cover(entry.track, 42),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                entry.track.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                entry.track.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: _muted, fontSize: 10),
              ),
              _trackStatusBadges(entry.track),
            ],
          ),
        ),
        if (_controller.isNativeQueue &&
            _controller.snapshot?.capabilities.remove == true)
          IconButton(
            key: ValueKey('queue-remove-${entry.id}'),
            tooltip: '${entry.track.title} aus Spotify-Warteschlange entfernen',
            onPressed: _controller.canRemoveQueue(entry)
                ? () => unawaited(
                    _controller.removeQueue(entry, expectedRevision: revision),
                  )
                : null,
            icon: const Icon(Icons.remove_circle_outline, size: 19),
          ),
        if (_controller.isSpotify || entry.track.spotifyUrl != null)
          IconButton(
            tooltip: 'Details zu ${entry.track.title}',
            onPressed: () => _trackDetails(entry.track),
            icon: const Icon(Icons.more_horiz, size: 18),
          ),
      ],
    ),
  );

  Widget _nowPlaying(double width) => ListenableBuilder(
    listenable: _playback,
    builder: (context, _) => _nowPlayingContent(width),
  );

  Widget _nowPlayingContent(double width) {
    final sample = _playback.snapshot;
    final current = sample?.mode == 'spotify'
        ? sample?.currentlyPlaying
        : _controller.snapshot?.currentlyPlaying;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFF242424))),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (current?.imageUrl != null)
                _cover(current!, 42)
              else
                Container(
                  width: 42,
                  height: 42,
                  decoration: BoxDecoration(
                    color: const Color(0xFF202020),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Icon(Icons.music_note_outlined, color: _muted),
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      current?.title ?? 'Keine Wiedergabe verbunden',
                      key: const Key('current-track'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      current?.artist ??
                          (_controller.isSpotify
                              ? 'In Spotify einen Titel starten.'
                              : 'Die Demo spielt keine Musik ab.'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: _muted, fontSize: 11),
                    ),
                  ],
                ),
              ),
              if (current != null &&
                  (_controller.isSpotify || current.spotifyUrl != null))
                IconButton(
                  tooltip: 'Aktueller Titel: Details und Song-Radio',
                  onPressed: () => _trackDetails(current),
                  icon: const Icon(Icons.more_horiz),
                ),
              if (_controller.isSpotify) ...[
                const SizedBox(width: 12),
                const Icon(Icons.queue_music, size: 28, semanticLabel: 'Musikdienst'),
              ],
              if (width >= 650) ...[
                const SizedBox(width: 20),
                const Icon(Icons.shield_outlined, size: 18, color: _accent),
                const SizedBox(width: 8),
                const Text(
                  'Wiedergabe ohne Gaststeuerung',
                  style: TextStyle(color: _muted, fontSize: 12),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          _playbackTimeline(),
        ],
      ),
    );
  }

  Widget _playbackTimeline() {
    final sample = _playback.snapshot;
    final available = _playback.hasTiming && !_playback.isStale;
    final elapsed = available ? _time(_playback.positionMs!) : '--:--';
    final total = available ? _time(sample!.durationMs!) : '--:--';
    final remaining = available
        ? _time(_playback.remainingMs!, roundUp: true)
        : '--:--';
    final status =
        _playback.failed || (_playback.hasTiming && _playback.isStale)
        ? 'Zeitangabe veraltet'
        : !available
        ? (sample?.currentlyPlaying == null
              ? 'Keine aktive Wiedergabe'
              : 'Zeitangabe nicht verfügbar')
        : !sample!.isPlaying
        ? 'Pausiert'
        : _playback.remainingMs == 0
        ? 'Titelende · Wiedergabe wird abgeglichen'
        : 'Wiedergabe läuft';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          key: const Key('playback-timeline'),
          label: 'Songfortschritt',
          value: available
              ? '$elapsed von $total, noch $remaining. $status'
              : status,
          child: ExcludeSemantics(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '$elapsed / $total',
                        key: const Key('playback-elapsed-total'),
                        style: const TextStyle(color: _muted, fontSize: 12),
                      ),
                    ),
                    Text(
                      'Noch $remaining',
                      key: const Key('playback-remaining'),
                      style: TextStyle(
                        color: available ? _accent : _muted,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 7),
                // An indicator, never a Slider or a gesture target.
                LinearProgressIndicator(
                  key: const Key('playback-progress'),
                  value: available ? _playback.fraction! : 0,
                  minHeight: 5,
                  color: _accent,
                  backgroundColor: const Color(0xFF303030),
                  borderRadius: BorderRadius.circular(3),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 5),
        Text(
          status,
          key: const Key('playback-status'),
          style: const TextStyle(color: _muted, fontSize: 11),
        ),
      ],
    );
  }

  static String _time(int milliseconds, {bool roundUp = false}) {
    final seconds = (milliseconds + (roundUp ? 999 : 0)) ~/ 1000;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  Future<void> _openUrl(Uri uri, {bool sameWindow = false}) async {
    try {
      final opened = widget.externalLauncher != null
          ? await widget.externalLauncher!(uri)
          : await launchUrl(
              uri,
              webOnlyWindowName: sameWindow ? '_self' : '_blank',
            );
      if (!opened) {
        throw StateError('Nicht geöffnet');
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Im Browser öffnen: $uri')));
    }
  }

  Widget _cover(Track track, double size) => track.imageUrl == null
      ? (track.spotifyUrl != null
            ? SizedBox(
                width: size,
                height: size,
                child: const Icon(Icons.album_outlined),
              )
            : _Artwork(
                seed: track.id.codeUnits.fold(0, (a, b) => a + b),
                size: size,
              ))
      : ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: Image.network(
            track.imageUrl!,
            width: size,
            height: size,
            fit: BoxFit.contain,
            errorBuilder: (_, error, stack) => SizedBox(
              width: size,
              height: size,
              child: const Icon(Icons.album_outlined),
            ),
          ),
        );
  void _trackDetails(Track track) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(track.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(track.artist),
          const SizedBox(height: 16),
          const Icon(Icons.queue_music, size: 28, semanticLabel: 'Musikdienst'),
          const SizedBox(height: 12),
          const Text(
            'Dieser Titel stammt von Spotify. Ein normaler Titelklick in Event-Q fügt nur zur Warteschlange hinzu.',
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Schließen'),
        ),
        FilledButton(
          key: const Key('open-song-radio'),
          onPressed: () {
            Navigator.pop(context);
            _showSongRadio(track);
          },
          child: const Text('Song-Radio öffnen'),
        ),
      ],
    ),
  );

  Widget _badge(String label, IconData icon) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(
      color: const Color(0xFF232C27),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 14, color: _accent),
        const SizedBox(width: 6),
        Text(
          label,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ],
    ),
  );

  Widget _error(String message, {required VoidCallback onRetry}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          message,
          style: const TextStyle(color: Color(0xFFFFD180), fontSize: 13),
        ),
        TextButton.icon(
          onPressed: onRetry,
          icon: const Icon(Icons.refresh),
          label: const Text('Erneut laden'),
        ),
      ],
    ),
  );

  Widget _delivery(QueueDelivery delivery) {
    final (icon, label) = switch (delivery.status) {
      DeliveryStatus.pending => (
        Icons.hourglass_top,
        delivery.planned ? 'Wird geplant' : 'Wird übertragen',
      ),
      DeliveryStatus.confirmed => (
        Icons.check_circle_outline,
        delivery.planned ? 'In Planungsliste' : 'Hinzugefügt',
      ),
      DeliveryStatus.failed => (Icons.error_outline, 'Abgelehnt'),
      DeliveryStatus.blocked => (
        Icons.info_outline,
        'Doppelter Wunsch verhindert',
      ),
      DeliveryStatus.unknown => (Icons.help_outline, 'Übertragung unklar'),
    };
    final title = '${delivery.track.title} · $label';
    final message = delivery.status == DeliveryStatus.unknown
        ? '${delivery.message} Nicht erneut senden; zuerst die Warteschlange prüfen. '
              'Dieser Titel bleibt in dieser App-Sitzung gesperrt.'
        : delivery.message ?? 'Die API verarbeitet deinen Wunsch.';
    final latest =
        _controller.deliveries.isNotEmpty &&
        identical(_controller.deliveries.first, delivery);
    return Semantics(
      key: ValueKey('delivery-status-${delivery.requestId}'),
      container: true,
      liveRegion: latest,
      label: '$title. $message',
      child: ExcludeSemantics(
        child: Card(
          color: const Color(0xFF202020),
          margin: const EdgeInsets.only(bottom: 8),
          child: ListTile(
            key: ValueKey('delivery-${delivery.requestId}'),
            leading: Icon(
              icon,
              color: delivery.status == DeliveryStatus.confirmed
                  ? _accent
                  : _muted,
            ),
            title: Text(title, style: const TextStyle(fontSize: 13)),
            subtitle: Text(
              message,
              style: const TextStyle(color: _muted, fontSize: 11),
            ),
          ),
        ),
      ),
    );
  }
}

/// Original abstract cover tiles drawn in Flutter, without third-party artwork.
class _Artwork extends StatelessWidget {
  const _Artwork({required this.seed, required this.size});
  final int seed;
  final double size;
  @override
  Widget build(BuildContext context) {
    const palettes = [
      [Color(0xFF1C6653), Color(0xFF16352B)],
      [Color(0xFFB37742), Color(0xFF4B2832)],
      [Color(0xFF4E6199), Color(0xFF222940)],
      [Color(0xFF9E4D6B), Color(0xFF3E254B)],
    ];
    final colors = palettes[seed % palettes.length];
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(size > 100 ? 8 : 4),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: colors,
          ),
        ),
        child: Stack(
          children: [
            Positioned(
              right: -size * 0.35,
              top: -size * 0.25,
              child: Container(
                width: size * 1.1,
                height: size * 1.1,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: const Color(0x5596E8BF),
                    width: size * 0.13,
                  ),
                ),
              ),
            ),
            Positioned(
              left: size * 0.16,
              bottom: size * 0.15,
              child: Transform.rotate(
                angle: -0.25,
                child: Container(
                  width: size * 0.57,
                  height: size * 0.18,
                  color: const Color(0x77E2F0D9),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:youtube_player_flutter/youtube_player_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/services/foreground_service.dart';
import '../../../../core/services/tmdb_service.dart';
import '../../../../core/services/ad_gate.dart';
import '../../../../features/movies/domain/entities/movie.dart';
import '../../../../features/movies/domain/entities/download_task.dart';
import '../../../../features/movies/presentation/providers/movie_provider.dart';
import '../../../../features/series/domain/entities/episode.dart';
import '../../../../features/series/domain/entities/season.dart';
import '../../../../features/series/domain/entities/series_option.dart';
import '../../../../features/movies/data/repositories/download_repository_impl.dart';
import '../../../../features/player/presentation/pages/video_player_page.dart';
import '../../../../providers.dart';
import '../../../../shared/utils/responsive_layout.dart';
import '../../../../shared/widgets/energy_flow_border.dart';
import '../../../../shared/widgets/torrent_loading_dialog.dart';
import '../../domain/entities/addon.dart';
import '../../domain/entities/torrent_stream.dart';
import '../providers/addons_provider.dart';
import '../../data/datasources/torrent_streaming_service.dart';
import '../../../cast/services/media_proxy_service.dart';
import '../../../cast/presentation/widgets/cast_button.dart';
import '../../../movies/domain/entities/watch_history.dart';
import '../../../movies/presentation/providers/history_provider.dart';
import 'addons_manager_page.dart';

class StreamListPage extends ConsumerStatefulWidget {
  const StreamListPage({
    super.key,
    required this.movieName,
    required this.poster,
    this.year,
    required this.tmdbId,
    this.isSeries = false,
    this.seriesEpisodeKey,
  });

  final String movieName;
  final String poster;
  final String? year;
  final String tmdbId;
  final bool isSeries;

  /// Cuando se abre UN episodio concreto de una serie (desde el selector
  /// temporadas/capítulos), `seasonNumber:episodeNumber`. En ese modo la
  /// página NO muestra el selector; resuelve el imdbId y carga DIRECTAMENTE
  /// los streams del addon para ese capítulo (`series/{imdb}:{S}:{E}`).
  final String? seriesEpisodeKey;

  /// ¿Esta instancia está en modo "episodio dedicado"?
  bool get isEpisodeMode => isSeries && seriesEpisodeKey != null;

  @override
  ConsumerState<StreamListPage> createState() => _StreamListPageState();
}

class _StreamListPageState extends ConsumerState<StreamListPage>
    with TickerProviderStateMixin {
  late TabController _tabController;
  String? _imdbId;
  String? _backdrop;
  bool _resolving = true;

  // Metadatos TMDB mostrados en el header.
  double? _rating;
  String? _overview;

  // Series
  List<dynamic> _seasons = [];
  List<Map<String, dynamic>> _episodes = [];
  bool _seriesTabsReady = false;
  int _currentSeasonNumber = 1;

  // Último capítulo visto (para reabrir la temporada correcta y marcarlo).
  int? _lastWatchedSeason;
  int? _lastWatchedEpisode;
  final ScrollController _episodesScrollController = ScrollController();
  final Map<int, GlobalKey> _episodeItemKeys = {};

  // Streams
  Map<int, List<TorrentStream>> _streamsByEpisode = {};
  // Agrupados por fuente para tabs Torrentio / Latam / Otros
  Map<int, Map<String, List<TorrentStream>>> _groupedBySource = {};
  bool _loadingStreams = false;
  String? _streamsError;
  int? _activeEpisodeNumber;
  late TabController _sourceTabController;

  /// El addon de Latam respondió "Tu acceso no es válido" (token expirado).
  bool _latamAccessInvalid = false;

  // ── K7MOVIE: catálogo propio de Supabase (coincidencia por tmdb_id) ──
  bool _k7Loading = true;
  Movie? _k7Movie;
  List<VideoOption> _k7MovieOptions = const [];
  String? _k7SeriesId;
  String? _k7SeriesName;
  String? _k7SeriesImage;
  List<SeriesOption> _k7SeriesOptions = const [];
  List<EpisodeUrl> _k7EpisodeUrls = const [];
  String? _k7EpisodeId;

  /// ¿El título abierto existe en el catálogo propio (K7MOVIE)?
  bool get _hasK7Match =>
      widget.isSeries ? _k7SeriesId != null : _k7Movie != null;

  // Tráiler (4ta tab): carga perezosa al abrirla por primera vez.
  bool _trailerLoaded = false;
  bool _loadingTrailer = false;
  YoutubePlayerController? _ytController;
  StreamSubscription? _ytSubscription;
  Map<String, String>? _trailer; // {'key', 'name'}
  Map<String, String?>? _director; // {'name', 'photo'}
  List<Map<String, String?>> _cast = []; // {'name', 'character', 'photo'}

  // Recomendadas TMDB (tab Tráiler): hasta 10 títulos relacionados.
  List<Map<String, dynamic>> _tmdbRecommendations = [];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 1, vsync: this);
    // Tráiler es la primera tab y arranca seleccionada (dispara su carga).
    _sourceTabController = TabController(length: 4, vsync: this);
    _sourceTabController.addListener(_onSourceTabChanged);
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _onSourceTabChanged());
    _resolveImdb();
    _loadK7Match();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _sourceTabController.removeListener(_onSourceTabChanged);
    _sourceTabController.dispose();
    _episodesScrollController.dispose();
    _ytSubscription?.cancel();
    _ytController?.close();
    super.dispose();
  }

  /// Carga perezosa de la tab Tráiler (videos + créditos TMDB).
  void _onSourceTabChanged() {
    if (_sourceTabController.index == 0 &&
        !_trailerLoaded &&
        !_loadingTrailer) {
      _loadTrailerTab();
    }
  }

  Future<void> _loadTrailerTab() async {
    setState(() => _loadingTrailer = true);
    try {
      final results = await Future.wait([
        TmdbService.getTrailer(widget.tmdbId, isSeries: widget.isSeries),
        TmdbService.getCredits(widget.tmdbId, isSeries: widget.isSeries),
        // Recomendadas: TMDB devuelve 10 títulos relacionados con ESTE título.
        TmdbService.getRecommendations(widget.tmdbId, widget.isSeries),
      ]);
      if (!mounted) return;
      final credits = results[1] as Map<String, dynamic>;
      final trailer = results[0] as Map<String, String>?;
      final recommendations = results[2] as List<Map<String, dynamic>>;
      setState(() {
        _trailer = trailer;
        if (trailer != null) {
          _ytController = YoutubePlayerController.fromVideoId(
            videoId: trailer['key']!,
            autoPlay: false,
          );
          _ytSubscription ??= _ytController!.stream.listen((value) {
            if (value.playerState == PlayerState.ended) {
              _ytController?.cueVideoById(
                videoId: _ytController!.metadata.videoId,
              );
            }
          });
        } else {
          _ytController = null;
        }
        final d = credits['director'];
        _director = d == null
            ? null
            : {'name': d['name']?.toString(), 'photo': d['photo']?.toString()};
        _cast = ((credits['cast'] as List?) ?? [])
            .whereType<Map>()
            .map((c) => {
                  'name': c['name']?.toString(),
                  'character': c['character']?.toString(),
                  'photo': c['photo']?.toString(),
                })
            .toList();
        _tmdbRecommendations = recommendations;
        _trailerLoaded = true;
        _loadingTrailer = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _trailerLoaded = true;
          _loadingTrailer = false;
        });
      }
    }
  }

  bool _isLatamStream(TorrentStream s) {
    final url = s.url ?? '';
    final name = s.name.toLowerCase();
    return url.contains('roydr-m3u-add') ||
        url.contains('addonlatam') ||
        url.contains('duckdns') ||
        name.contains('latam');
  }

  /// Detecta los "streams" que en realidad son un aviso del addon
  /// (p. ej. Addon Latam devuelve `Tu acceso no es válido...` sin URL).
  bool _isAddonAccessNotice(TorrentStream s) {
    final hasUrl = s.url != null && s.url!.isNotEmpty;
    final hasHash = s.infoHash != null && s.infoHash!.isNotEmpty;
    if (hasUrl || hasHash) return false;
    final t = '${s.name} ${s.title}'.toLowerCase();
    return t.contains('acceso') ||
        t.contains('válido') ||
        t.contains('valido') ||
        t.contains('inicia sesión') ||
        t.contains('inicia sesion');
  }

  Future<void> _resolveImdb() async {
    setState(() => _resolving = true);
    final imdb = widget.isSeries
        ? await TmdbService.getSeriesImdbId(widget.tmdbId)
        : await TmdbService.getImdbId(widget.tmdbId);

    String? backdrop;
    double? rating;
    String? overview;
    try {
      final meta = widget.isSeries
          ? await TmdbService.getSeriesMetadata(widget.tmdbId)
          : await TmdbService.getMovieMetadata(widget.tmdbId);
      backdrop = meta?['backdrop'] as String?;
      rating = (meta?['rating'] as num?)?.toDouble();
      overview = meta?['description'] as String?;
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      _imdbId = imdb;
      _backdrop = backdrop;
      _rating = rating;
      _overview = overview;
      _resolving = false;
    });
    if (widget.isEpisodeMode) {
      // Modo "episodio dedicado": el selector temporadas/capítulos ya se vio;
      // aquí cargamos los enlaces del capítulo específico con el addon.
      await _loadEpisodeStreams();
    } else if (widget.isSeries) {
      await _loadSeriesSeasons();
    } else {
      await _loadStreams('movie', imdb ?? '');
    }
  }

  /// Carga los streams del addon para el capítulo exacto
  /// (`series/{imdb}:{season}:{episode}`) en modo episodio dedicado.
  Future<void> _loadEpisodeStreams() async {
    final key = widget.seriesEpisodeKey;
    final imdb = _imdbId;
    if (key == null || imdb == null) {
      if (mounted) {
        setState(() {
          _streamsError =
              'No se pudo identificar el episodio en IMDb. Verifica que tengas conectados tus addons.';
        });
      }
      return;
    }
    await _loadStreams('series', '$imdb:$key');
  }

  Future<void> _loadSeriesSeasons() async {
    final seasons = await TmdbService.getSeriesSeasons(widget.tmdbId);
    await _loadLastWatchedEpisode();
    if (!mounted) return;
    setState(() {
      _seasons = seasons;
      if (seasons.isNotEmpty) {
        _tabController.dispose();
        _tabController = TabController(
            length: seasons.length, vsync: this);
        // Abrir directamente la temporada del último capítulo visto.
        final lastSeason = _lastWatchedSeason;
        if (lastSeason != null) {
          final idx = seasons.indexWhere(
              (s) => (s['season_number'] as int?) == lastSeason);
          if (idx >= 0) _tabController.index = idx;
        }
      }
      _seriesTabsReady = true;
    });
    if (seasons.isNotEmpty) {
      final int seasonNumber;
      final lastSeason = _lastWatchedSeason;
      if (lastSeason != null &&
          seasons.any((s) => (s['season_number'] as int?) == lastSeason)) {
        seasonNumber = lastSeason;
      } else {
        seasonNumber = (seasons.first['season_number'] as int?) ?? 1;
      }
      await _loadEpisodes(seasonNumber);
    }
  }

  /// Lee del historial el capítulo más reciente de esta serie y extrae
  /// temporada/episodio de la clave sintética `<tmdbId>:<S>:<E>`.
  Future<void> _loadLastWatchedEpisode() async {
    try {
      if (ref.read(historyProvider).valueOrNull == null) {
        await ref.read(historyProvider.notifier).loadHistory();
      }
      final history =
          ref.read(historyProvider).valueOrNull ?? const <WatchHistory>[];
      WatchHistory? latest;
      for (final h in history) {
        if (h.mediaType != 'series' || !_isHistoryForThisSeries(h)) continue;
        if (_seasonEpisodeFromHistory(h) == null) continue;
        if (latest == null || h.lastWatchedAt.isAfter(latest.lastWatchedAt)) {
          latest = h;
        }
      }
      if (latest == null) return;
      final se = _seasonEpisodeFromHistory(latest);
      if (!mounted) return;
      setState(() {
        _lastWatchedSeason = se?.season;
        _lastWatchedEpisode = se?.episode;
      });
    } catch (_) {}
  }

  /// ¿Este registro de historial pertenece a la serie abierta? Se acepta el
  /// tmdbId (clave de las series inteligentes) y también el UUID del catálogo
  /// K7 (registros antiguos guardados por la tab K7MOVIE).
  bool _isHistoryForThisSeries(WatchHistory h) =>
      h.mediaId == widget.tmdbId ||
      (_k7SeriesId != null && h.mediaId == _k7SeriesId);

  /// Identificador estable por capítulo para el historial de las series
  /// inteligentes: `<tmdbId>:<temporada>:<episodio>`. Así cada capítulo
  /// guarda su propio progreso en lugar de compartir uno solo.
  String _episodeHistoryId(int season, int episode) =>
      '${widget.tmdbId}:$season:$episode';

  /// Extrae temporada/episodio de un registro de historial (clave nueva o
  /// subtítulo antiguo tipo "S1 E5").
  ({int season, int episode})? _seasonEpisodeFromHistory(WatchHistory h) {
    final epId = h.episodeId;
    if (epId != null && epId.isNotEmpty) {
      final m = RegExp(r':(\d+):(\d+)$').firstMatch(epId);
      if (m != null) {
        return (
          season: int.parse(m.group(1)!),
          episode: int.parse(m.group(2)!),
        );
      }
    }
    final sub = h.subtitle;
    if (sub != null && sub.isNotEmpty) {
      final m = RegExp(r'S(\d+)\s*E(\d+)', caseSensitive: false).firstMatch(sub);
      if (m != null) {
        return (
          season: int.parse(m.group(1)!),
          episode: int.parse(m.group(2)!),
        );
      }
    }
    return null;
  }

  Future<void> _loadEpisodes(int seasonNumber) async {
    _episodeItemKeys.clear();
    setState(() => _currentSeasonNumber = seasonNumber);
    final eps = await TmdbService.getSeriesEpisodes(widget.tmdbId, seasonNumber);
    if (!mounted) return;
    setState(() => _episodes = eps);
    if (seasonNumber == _lastWatchedSeason) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToEpisode(_lastWatchedEpisode);
      });
    }
  }

  /// Desplaza la lista para dejar visible el último capítulo visto.
  void _scrollToEpisode(int? episodeNumber) {
    if (episodeNumber == null) return;
    final index = _episodes.indexWhere(
        (e) => (e['episodeNumber'] as int?) == episodeNumber);
    if (index < 0) return;

    final existingCtx = _episodeItemKeys[episodeNumber]?.currentContext;
    if (existingCtx != null) {
      Scrollable.ensureVisible(
        existingCtx,
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeOutCubic,
        alignment: 0.35,
      );
      return;
    }

    // El capítulo está fuera de pantalla (ListView.builder todavía no lo
    // construyó): estimar la posición por índice y luego centrarlo.
    if (!_episodesScrollController.hasClients) return;
    final position = _episodesScrollController.position;
    final fraction = _episodes.length <= 1
        ? 0.0
        : index / (_episodes.length - 1);
    final target = (position.maxScrollExtent * fraction)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    _episodesScrollController
        .animateTo(
          target,
          duration: const Duration(milliseconds: 420),
          curve: Curves.easeOutCubic,
        )
        .then((_) {
      if (!mounted) return;
      final ctx = _episodeItemKeys[episodeNumber]?.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        alignment: 0.35,
      );
    });
  }

  Future<void> _loadStreams(String type, String id) async {
    setState(() {
      _loadingStreams = true;
      _streamsError = null;
      _latamAccessInvalid = false;
    });
    try {
      final controller = ref.read(addonsProvider.notifier);
      await controller.load();
      final addons = ref.read(addonsProvider).valueOrNull ?? [];
      final allStreams = <TorrentStream>[];
      final grouped = <String, List<TorrentStream>>{
        'torrentio': [],
        'latam': [],
        'otros': [],
      };
      var latamAccessInvalid = false;
      for (final addon in addons) {
        final streams = await ref
            .read(addonRepositoryProvider)
            .getStreams(addon: addon, imdbId: id, type: type);
        final host = Uri.tryParse(addon.manifestUrl)?.host.toLowerCase() ?? '';
        String cat;
        if (host.contains('torrentio')) {
          cat = 'torrentio';
        } else if (host.contains('addonlatam') ||
            host.contains('duckdns') ||
            host.contains('roydr-m3u-add')) {
          cat = 'latam';
        } else {
          // Fallback por contenido si el host no es reconocido
          cat = 'otros';
        }
        // Si el host no se reconoce pero el stream parece latam por URL, corregir
        for (final s in streams) {
          final streamCat =
              (cat == 'otros' && _isLatamStream(s)) ? 'latam' : cat;
          // Aviso de token expirado ("Tu acceso no es válido"): no es un
          // enlace reproducible, se muestra como aviso accionable.
          if (_isAddonAccessNotice(s)) {
            if (streamCat == 'latam' ||
                host.contains('addonlatam') ||
                host.contains('duckdns')) {
              latamAccessInvalid = true;
            }
            continue;
          }
          allStreams.add(s);
          grouped[streamCat]!.add(s);
        }
      }
      if (!mounted) return;
      setState(() {
        _latamAccessInvalid = latamAccessInvalid;
        _streamsByEpisode = {_activeEpisodeNumber ?? 0: allStreams};
        _groupedBySource = {_activeEpisodeNumber ?? 0: grouped};
        _loadingStreams = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _streamsError = 'Error al obtener streams: $e';
          _loadingStreams = false;
        });
      }
    }
  }

  /// Busca en Supabase el título abierto por `tmdb_id` y trae sus enlaces
  /// guardados para la tab K7MOVIE. En series solo el capítulo seleccionado.
  Future<void> _loadK7Match() async {
    final tmdbId = widget.tmdbId.trim();
    if (tmdbId.isEmpty) {
      if (mounted) setState(() => _k7Loading = false);
      return;
    }
    try {
      if (widget.isSeries) {
        final repo = ref.read(seriesRepositoryProvider);
        final series = await repo.getSeriesByTmdbId(tmdbId);
        if (series == null) {
          if (mounted) setState(() => _k7Loading = false);
          return;
        }
        final options = await repo.getSeriesOptions(series.id);
        var urls = <EpisodeUrl>[];
        String? episodeId;

        // Modo episodio dedicado: solo el capítulo al que entró el usuario.
        final key = widget.seriesEpisodeKey;
        if (key != null) {
          final parts = key.split(':');
          final seasonNumber =
              int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 1;
          final episodeNumber =
              int.tryParse(parts.length > 1 ? parts[1] : '') ?? 1;
          final seasons = await repo.getSeasonsForSeries(series.id);
          Season? season;
          for (final s in seasons) {
            if (s.seasonNumber == seasonNumber) {
              season = s;
              break;
            }
          }
          if (season != null) {
            final episodes = await repo.getEpisodesForSeason(season.id);
            Episode? episode;
            for (final e in episodes) {
              if (e.episodeNumber == episodeNumber) {
                episode = e;
                break;
              }
            }
            if (episode != null) {
              episodeId = episode.id;
              urls = episode.urls
                  .where((u) => u.url.trim().isNotEmpty)
                  .toList();
              if (urls.isEmpty && episode.url.trim().isNotEmpty) {
                urls = [
                  EpisodeUrl(
                    url: episode.url,
                    quality: 'Auto',
                    extractionAlgorithm: episode.extractionAlgorithm,
                  )
                ];
              }
            }
          }
        }

        if (!mounted) return;
        setState(() {
          _k7SeriesId = series.id;
          _k7SeriesName = series.name;
          _k7SeriesImage = series.imagePath;
          _k7SeriesOptions = options;
          _k7EpisodeUrls = urls;
          _k7EpisodeId = episodeId;
          _k7Loading = false;
        });
      } else {
        final repo = ref.read(movieRepositoryProvider);
        final movie = await repo.getMovieByTmdbId(tmdbId);
        final options =
            movie == null ? <VideoOption>[] : await repo.getVideoOptions(movie.id);
        if (!mounted) return;
        setState(() {
          _k7Movie = movie;
          _k7MovieOptions = options;
          _k7Loading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _k7Loading = false);
    }
  }

  /// Reproduce un enlace guardado en K7MOVIE (película) reutilizando el
  /// reproductor y su extractor de enlaces.
  Future<void> _playK7MovieOption(VideoOption option) async {
    final movie = _k7Movie;
    if (movie == null) return;
    ref.read(moviesProvider.notifier).incrementViews(movie.id);
    final others =
        _k7MovieOptions.where((o) => o.id != option.id).toList();
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName: movie.name,
          videoOptions: [option, ...others],
          subtitleUrl: movie.subtitleUrl,
          mediaId: movie.id,
          mediaType: 'movie',
          imagePath: movie.imagePath,
          creditsStartTime: movie.creditsStartTime,
          extractionAlgorithm: option.extractionAlgorithm,
          tmdbId: widget.tmdbId,
        ),
      ),
    );
  }

  /// Reproduce un enlace de capítulo guardado en K7MOVIE (series).
  Future<void> _playK7EpisodeUrl(EpisodeUrl eUrl) async {
    final seriesId = _k7SeriesId;
    if (seriesId == null) return;
    SeriesOption? option;
    for (final o in _k7SeriesOptions) {
      if (o.id == eUrl.optionId) {
        option = o;
        break;
      }
    }
    if (option == null && _k7SeriesOptions.isNotEmpty) {
      option = _k7SeriesOptions.first;
    }
    final key = widget.seriesEpisodeKey ?? '';
    final parts = key.split(':');
    final seasonNumber = parts.isNotEmpty ? parts[0] : '1';
    final episodeNumber = parts.length > 1 ? parts[1] : '1';
    // Si no hay id de capítulo del catálogo, usar la clave de temporada y
    // episodio para que el progreso NO se comparta entre capítulos.
    final trackId =
        _k7EpisodeId ?? '$seriesId:$seasonNumber:$episodeNumber';
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName:
              '${_k7SeriesName ?? widget.movieName} - S$seasonNumber E$episodeNumber',
          mediaId: seriesId,
          episodeId: trackId,
          // El progreso se guarda con el tmdbId y la clave sintética
          // `<tmdbId>:S:E` para que la pantalla inteligente lo muestre
          // (los UUID del catálogo no los reconoce).
          historyMediaId: widget.tmdbId,
          historyEpisodeId: _episodeHistoryId(
              int.tryParse(seasonNumber) ?? 1,
              int.tryParse(episodeNumber) ?? 1),
          mediaType: 'series',
          imagePath: _k7SeriesImage ?? widget.poster,
          subtitleLabel: 'S$seasonNumber E$episodeNumber',
          extractionAlgorithm: eUrl.extractionAlgorithm,
          tmdbId: widget.tmdbId,
          seasonNumber: int.tryParse(seasonNumber),
          episodeNumber: int.tryParse(episodeNumber),
          smartEpisodePageBuilder: (season, episode) => StreamListPage(
                movieName:
                    '${(_k7SeriesName ?? widget.movieName).split(' · ').first} · S$season E$episode',
                poster: _k7SeriesImage ?? widget.poster,
                tmdbId: widget.tmdbId,
                isSeries: true,
                seriesEpisodeKey: '$season:$episode',
              ),
          videoOptions: [
            VideoOption(
              id: trackId,
              movieId: seriesId,
              serverImagePath: option?.serverImagePath ?? '',
              resolution: eUrl.quality ?? option?.resolution ?? 'Auto',
              videoUrl: eUrl.url,
              extractionAlgorithm: eUrl.extractionAlgorithm,
            ),
          ],
        ),
      ),
    );
  }

  /// Abre el selector de transmisión (Chromecast/WVC) para una película
  /// guardada en K7MOVIE, igual que en el catálogo original.
  void _castK7MovieOption(VideoOption option) {
    final movie = _k7Movie;
    if (movie == null) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141414),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => CastButton(
        videoUrl: option.videoUrl,
        title: movie.name,
        imageUrl: movie.imagePath,
        headers: {
          'Referer': option.videoUrl,
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36',
        },
        algorithm: option.extractionAlgorithm,
        mediaId: movie.id,
        mediaType: 'movie',
        videoOptionId: option.id,
        showImmediately: true,
      ),
    );
  }

  /// Abre el selector de transmisión para el capítulo guardado en K7MOVIE.
  void _castK7EpisodeUrl(EpisodeUrl eUrl) {
    final seriesId = _k7SeriesId;
    if (seriesId == null) return;
    final parts = (widget.seriesEpisodeKey ?? '').split(':');
    final seasonNumber = parts.isNotEmpty ? parts[0] : '1';
    final episodeNumber = parts.length > 1 ? parts[1] : '1';
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141414),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => CastButton(
        videoUrl: eUrl.url,
        title:
            '${_k7SeriesName ?? widget.movieName} - S$seasonNumber E$episodeNumber',
        imageUrl: _k7SeriesImage ?? widget.poster,
        headers: {
          'Referer': eUrl.url,
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36',
        },
        algorithm: eUrl.extractionAlgorithm,
        mediaId: seriesId,
        episodeId: _k7EpisodeId,
        mediaType: 'series',
        subtitleLabel: widget.seriesEpisodeKey != null
            ? 'S$seasonNumber E$episodeNumber'
            : null,
        videoOptionId: eUrl.optionId,
        showImmediately: true,
      ),
    );
  }

  Future<void> _play(TorrentStream stream) async {
    String? directUrl = stream.url;
    TorrentPlaybackSession? torrentSession;
    TorrentStreamingHandle? torrentHandle;

    final isTorrent =
        stream.infoHash != null && stream.infoHash!.isNotEmpty;
    final willUseTorrent =
        isTorrent && (stream.url == null || stream.url!.isEmpty);
    print('🎬 [STREAM_PLAY] stream.name=${stream.name} isTorrent=$isTorrent hasUrl=${stream.url != null && stream.url!.isNotEmpty} willUseTorrent=$willUseTorrent');
    // Anuncio recompensado ANTES de reproducir, tanto para torrents como para
    // streams http directos (Addon Latam / otros): desbloquea la acción.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: widget.tmdbId,
      mediaType: widget.isSeries ? 'series' : 'movie',
    );
    if (!adOk || !mounted) return;

    if (directUrl == null || directUrl.isEmpty) {
      if (stream.infoHash == null || stream.infoHash!.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text('Este enlace no se puede reproducir (falta infohash).')),
        );
        return;
      }
      // Sin debrid: reproducimos el torrent directamente con libtorrent.
      if (!mounted) return;

      // Notifier para progreso de descarga en tiempo real.
      final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);

      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
      );

      try {
        print('TORRENT_DBG: llamando startStreaming() infohash=${stream.infoHash} fileIdx=${stream.fileIdx} '
            'seeders=${stream.seeders} peers=${stream.peers} size=${stream.sizeBytes}');
        final handle = await TorrentStreamingService.instance.startStreaming(
          infoHash: stream.infoHash!,
          fileIndex: stream.fileIdx,
          knownSizeBytes: stream.sizeBytes,
          progressToReport: progressNotifier,
          resumeFromCache: true,
        );
        torrentSession = handle.session;
        torrentHandle = handle;
        directUrl = handle.session.localPath;
        // Conecta el progreso real del torrent al círculo giratorio del diálogo,
        // igual que hace _launchWvcCast. Así el % (medido contra el torrent
        // completo vía piezas nativas) se ve mientras se pone en marcha.
        handle.progress.addListener(() => progressNotifier.value = handle.progress.value);
        print('TORRENT_DBG: startStreaming() OK streamId=${handle.session.streamId} '
            'localPath=${handle.session.localPath} (descarga continúa en 2º plano)');
      } catch (e, st) {
        print('TORRENT_DBG: start() FALLÓ: $e\n$st');
        // El torrent fue liberado porque se tocó OTRO enlace mientras este
        // seguía descargando. El diálogo de ESE flow ya no está (el usuario lo
        // cerró para tocar el nuevo); solo volvemos sin pop ni error para no
        // interferir con la sesión nueva.
        if (e is TorrentReleasedException) return;
        if (mounted) {
          Navigator.of(context, rootNavigator: true).pop();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('No se pudo reproducir el torrent: $e')),
          );
        }
        return;
      }
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      print('TORRENT_DBG: dialog cerrado, arrancando player con url=$directUrl');
    }

    final url = directUrl;
    if (url == null || url.isEmpty) return;

    // Algoritmo 4 = stream local de libtorrent (infoHash SIN URL directa).
    // Algoritmo 5 = stream http directo (Addon Latam / debrid con URL).
    // 1, 2 y 3 quedan intactos para los flujos de scraper que los usan.
    final algo = willUseTorrent ? 4 : 5;
    print('🎬 [STREAM_PLAY] URL=$url computed algo=$algo (willUseTorrent=$willUseTorrent)');

    final option = VideoOption(
      id: _imdbId ?? '',
      movieId: widget.tmdbId,
      serverImagePath: widget.poster,
      resolution: stream.quality ?? 'Auto',
      videoUrl: url,
      language: stream.language,
      extractionAlgorithm: algo,
    );

    // Historial POR CAPÍTULO en series inteligentes. Antes se guardaba con
    // episodeId null y todos los capítulos compartían el mismo progreso.
    String? historyEpisodeId;
    String? historySubtitle;
    int? historySeason;
    int? historyEpisode;
    if (widget.isSeries) {
      final key = widget.seriesEpisodeKey;
      if (key != null && key.isNotEmpty) {
        final parts = key.split(':');
        historySeason = int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 1;
        historyEpisode = int.tryParse(parts.length > 1 ? parts[1] : '') ?? 1;
      } else if (_activeEpisodeNumber != null) {
        historySeason = _currentSeasonNumber;
        historyEpisode = _activeEpisodeNumber;
      }
      if (historySeason != null && historyEpisode != null) {
        historyEpisodeId = _episodeHistoryId(historySeason, historyEpisode);
        historySubtitle = 'S$historySeason E$historyEpisode';
      }
    }

    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName: '${widget.movieName}${widget.isSeries && _activeEpisodeNumber != null ? ' · E${_activeEpisodeNumber}' : ''}',
          videoOptions: [option],
          mediaId: widget.tmdbId,
          episodeId: historyEpisodeId,
          mediaType: widget.isSeries ? 'series' : 'movie',
          imagePath: widget.poster,
          subtitleLabel: historySubtitle,
          extractionAlgorithm: algo,
          torrentDownloadProgress: torrentHandle,
          skipAd: true,
          tmdbId: widget.tmdbId,
          seasonNumber: historySeason,
          episodeNumber: historyEpisode,
          smartEpisodePageBuilder: widget.isSeries
              ? (season, episode) => StreamListPage(
                    movieName:
                        '${widget.movieName.split(' · ').first} · S$season E$episode',
                    poster: widget.poster,
                    tmdbId: widget.tmdbId,
                    isSeries: true,
                    seriesEpisodeKey: '$season:$episode',
                  )
              : null,
          externalSubtitles: [
            for (final s in stream.subtitles)
              SubtitleInfo(language: s.language, url: s.url)
          ],
        ),
      ),
    );
    print('TORRENT_DBG: el player cerró (devolvió). sessionToStop=${torrentSession != null}');
    final sessionToStop = torrentSession;
    if (sessionToStop != null) {
      print('TORRENT_DBG: llamando stop() para liberar el torrent');
      await TorrentStreamingService.instance.stop(sessionToStop);
      print('TORRENT_DBG: stop() hecho');
    }
  }

  @override
  Widget build(BuildContext context) {
    // Solo series muestra barra superior, y únicamente con las tabs de
    // temporada (sin título repetido). La flecha va flotante sobre el fondo.
    final showSeasonTabs = widget.isSeries &&
        !widget.isEpisodeMode &&
        _seriesTabsReady &&
        _seasons.isNotEmpty;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: showSeasonTabs
          ? PreferredSize(
              preferredSize: const Size.fromHeight(kTextTabBarHeight + 4),
              child: Container(
                color: Colors.black,
                child: SafeArea(
                  bottom: false,
                  top: true,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                    child: EnergyFlowBorder(
                      borderRadius: 10,
                      borderWidth: 1.2,
                      backgroundColor: const Color(0xFF0E0E0E),
                      child: Row(
                        children: [
                          Expanded(
                            child: TabBar(
                              controller: _tabController,
                              isScrollable: true,
                              indicatorColor: const Color(0xFF00A3FF),
                              indicatorWeight: 2,
                              indicatorSize: TabBarIndicatorSize.label,
                              labelColor: const Color(0xFF00A3FF),
                              unselectedLabelColor: Colors.white54,
                              labelStyle: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13),
                              onTap: (i) {
                                final seasonNumber =
                                    (_seasons[i]['season_number'] as int?) ??
                                        i + 1;
                                _loadEpisodes(seasonNumber);
                              },
                              tabs: [
                                for (final s in _seasons)
                                  Tab(text: 'T${s['season_number']}')
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            )
          : null,
      body: _resolving
          ? const Center(
              child: CircularProgressIndicator(color: Color(0xFF00A3FF)))
          : Stack(
              children: [
                _buildBody(),
                // Flecha de retroceso siempre visible, flotante en la esquina
                // superior derecha sobre el fondo (a la izquierda taparía el
                // póster). No gasta barra negra.
                Positioned(
                  top: 0,
                  right: 0,
                  child: SafeArea(
                    bottom: false,
                    left: false,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6, top: 6),
                      child: Material(
                        color: Colors.black.withValues(alpha: 0.45),
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () => Navigator.maybePop(context),
                          child: const Padding(
                            padding: EdgeInsets.all(8),
                            child: Icon(
                              Icons.arrow_back,
                              color: Colors.white,
                              size: 22,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  Widget _buildBody() {
    if (_imdbId == null) {
      // Sin IMDb, pero con coincidencia en K7MOVIE, mostramos igual el
      // header y las tabs: los enlaces guardados no dependen de IMDb.
      if (_k7Loading) {
        return const Center(
          child: CircularProgressIndicator(color: Color(0xFF00A3FF)),
        );
      }
      if (!_hasK7Match) {
        return SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: MediaQuery.of(context).size.height -
                  kToolbarHeight -
                  MediaQuery.of(context).padding.top,
            ),
            child: const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'No se pudo identificar la película en IMDb. Asegúrate de tener conectados tus addons.',
                  style: TextStyle(color: Colors.white38),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          ),
        );
      }
    }

    final addons = ref.watch(addonsProvider).valueOrNull ?? [];

    // El encabezado (fondo/póster/título) vive en un sliver: se desplaza
    // con el scroll vertical y libera todo el alto para los enlaces
    // (clave en horizontal). Las tabs y listas del body no se tocan.
    return NestedScrollView(
      headerSliverBuilder: (context, innerBoxIsScrolled) => [
        SliverToBoxAdapter(child: _buildHeader(addons)),
        const SliverToBoxAdapter(
          child: Divider(color: Colors.white10),
        ),
      ],
      body: widget.isEpisodeMode
          ? _buildStreamsSection(addons)
          : widget.isSeries
          ? (!_seriesTabsReady
                ? _buildBodyMessage(
                    const CircularProgressIndicator(
                        color: Color(0xFF00A3FF)),
                  )
                : _buildEpisodesList())
          : _buildStreamsSection(addons),
    );
  }

  /// Mensaje/estado centrado que hace scroll si no cabe en el alto
  /// disponible (en horizontal el header deja poco espacio al body y un
  /// Center pelado revienta con RenderFlex overflow).
  Widget _buildBodyMessage(Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints:
                BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(child: child),
          ),
        );
      },
    );
  }

  /// CTA para instalar addons (se usa en las tabs de fuentes cuando no hay
  /// ninguno instalado; la tab Tráiler muestra su contenido igual).
  Widget _buildNoAddonsCta() {
    return _buildBodyMessage(
      Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.extension_off,
                color: Colors.white24, size: 48),
            const SizedBox(height: 16),
            const Text('No tienes addons instalados.',
                style: TextStyle(color: Colors.white38)),
            const SizedBox(height: 12),
            FilledButton(
              style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF00A3FF)),
              onPressed: () => _openAddons(),
              child: const Text('Ir a Addons'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(List<InstalledAddon> addons) {
    final backdrop = _backdrop;
    final isLandscape = ResponsiveLayout.isLandscape(context);
    final hasBackdrop = backdrop != null && backdrop.isNotEmpty;
    final posterWidth = isLandscape ? 100.0 : 120.0;
    final posterHeight = isLandscape ? 150.0 : 180.0;

    return SizedBox(
      width: double.infinity,
      height: isLandscape ? 220 : 270,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 0. Fondo con el backdrop de TMDB (si está disponible).
          if (hasBackdrop)
            Image.network(
              backdrop,
              fit: BoxFit.cover,
              errorBuilder: (c, e, s) => const ColoredBox(
                color: Color(0xFF141414),
              ),
            )
          else
            const ColoredBox(color: Color(0xFF141414)),
          // 1. Fundido suave: la parte inferior de la portada se difumina
          //    con el fondo negro (sin cuadro de blur con borde marcado).
          //    Arriba la imagen queda nítida.
          Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.transparent,
                  Colors.transparent,
                  Colors.black.withValues(alpha: 0.35),
                  Colors.black.withValues(alpha: 0.85),
                  Colors.black,
                ],
                stops: const [0.0, 0.35, 0.55, 0.8, 1.0],
              ),
            ),
          ),
          // 3. Póster (mismo diseño que en detalles) + título + addons.
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                EnergyFlowBorder(
                  borderRadius: 12,
                  borderWidth: 1.5,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(11),
                    child: SizedBox(
                      width: posterWidth,
                      height: posterHeight,
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          widget.poster.isEmpty
                              ? const ColoredBox(
                                  color: Color(0xFF1A1A1A),
                                  child: Icon(Icons.movie_outlined,
                                      color: Colors.white24, size: 32),
                                )
                              : Image.network(
                                  widget.poster,
                                  fit: BoxFit.cover,
                                  errorBuilder: (c, e, s) => const ColoredBox(
                                    color: Color(0xFF1A1A1A),
                                    child: Icon(Icons.broken_image_outlined,
                                        color: Colors.white24),
                                  ),
                                ),
                          if ((_overview ?? '').isNotEmpty)
                            Positioned(
                              top: 6,
                              right: 6,
                              child: GestureDetector(
                                onTap: () => _showSynopsis(),
                                child: Container(
                                  padding: const EdgeInsets.all(4),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF00A3FF),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                        color: Colors.white38, width: 1),
                                    boxShadow: [
                                      BoxShadow(
                                        color: const Color(0xFF00A3FF)
                                            .withValues(alpha: 0.45),
                                        blurRadius: 8,
                                        spreadRadius: 1,
                                      ),
                                    ],
                                  ),
                                  child: const Icon(
                                    Icons.info,
                                    color: Colors.white,
                                    size: 14,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.movieName,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 24,
                          height: 1.1,
                          shadows: [
                            Shadow(
                              color: Colors.black45,
                              offset: Offset(0, 2),
                              blurRadius: 10,
                            ),
                            Shadow(color: Color(0xFF00A3FF), blurRadius: 10),
                          ],
                        ),
                      ),
                      if (widget.year != null || (_rating != null && _rating! > 0)) ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            if (widget.year != null) ...[
                              Text(widget.year!,
                                  style: const TextStyle(
                                      color: Colors.white54, fontSize: 14)),
                              if (_rating != null && _rating! > 0) ...[
                                const SizedBox(width: 8),
                                Container(
                                  width: 1,
                                  height: 12,
                                  color: Colors.white24,
                                ),
                                const SizedBox(width: 8),
                              ],
                            ],
                            if (_rating != null && _rating! > 0)
                              Row(
                                children: [
                                  const Icon(Icons.star_rounded,
                                      color: Colors.amber, size: 16),
                                  const SizedBox(width: 4),
                                  Text(
                                    '${_rating!.toStringAsFixed(1)} / 10',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          const Icon(Icons.extension,
                              size: 14, color: Color(0xFF00A3FF)),
                          const SizedBox(width: 4),
                          Text(
                            '${addons.length} addon(s)',
                            style: const TextStyle(
                                color: Colors.white38, fontSize: 12),
                          ),
                          const SizedBox(width: 8),
                          // + para agregar addons sin salir de la pantalla
                          // (al volver se recargan los enlaces solos).
                          Material(
                            color: const Color(0xFF00A3FF),
                            shape: const CircleBorder(),
                            child: InkWell(
                              customBorder: const CircleBorder(),
                              onTap: _openAddons,
                              child: const Padding(
                                padding: EdgeInsets.all(5),
                                child: Icon(Icons.add,
                                    color: Colors.white, size: 14),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEpisodesList() {
    const green = Color(0xFF00FF87);
    const magenta = Color(0xFFD400FF);
    const blue = Color(0xFF00A3FF);

    final historyList =
        ref.watch(historyProvider).valueOrNull ?? const <WatchHistory>[];

    // Progreso del capítulo actual de ESTA temporada.
    final episodeHistory = <int, WatchHistory>{};
    for (final h in historyList) {
      if (!_isHistoryForThisSeries(h)) continue;
      final se = _seasonEpisodeFromHistory(h);
      if (se == null || se.season != _currentSeasonNumber) continue;
      final prev = episodeHistory[se.episode];
      if (prev == null || h.lastWatchedAt.isAfter(prev.lastWatchedAt)) {
        episodeHistory[se.episode] = h;
      }
    }

    return RefreshIndicator(
      color: const Color(0xFF00A3FF),
      backgroundColor: const Color(0xFF141414),
      onRefresh: _refreshEpisodes,
      child: ListView.builder(
        controller: _episodesScrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
        itemCount: _episodes.length,
        itemBuilder: (context, index) {
          final ep = _episodes[index];
          final episodeNumber =
              (ep['episodeNumber'] as int?) ?? index + 1;
          final name = ep['name'] as String? ?? 'Episodio $episodeNumber';
          final image = ep['image'] as String? ?? '';

          final h = episodeHistory[episodeNumber];
          final progress = (h != null && h.totalDuration > 0)
              ? (h.lastPosition / h.totalDuration).clamp(0.0, 1.0)
              : 0.0;
          final isFinished = progress >= 0.9;
          final isPartial =
              h != null && !isFinished && h.lastPosition > 10000;
          final isLastWatched = _lastWatchedSeason == _currentSeasonNumber &&
              _lastWatchedEpisode == episodeNumber;

          // Magenta = visto parcialmente, verde = terminado.
          final accent = isFinished
              ? green
              : (isPartial ? magenta : blue);
          final statusText = isLastWatched
              ? (isFinished
                  ? 'Último visto · Terminado'
                  : 'Último visto · ${(progress * 100).round()}%')
              : isFinished
                  ? 'Terminado de ver'
                  : isPartial
                      ? 'Visto parcialmente · ${(progress * 100).round()}%'
                      : 'Episodio $episodeNumber';

          return Padding(
            key: _episodeItemKeys.putIfAbsent(
                episodeNumber, () => GlobalKey()),
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: EnergyFlowBorder(
              borderRadius: 12,
              borderWidth: isFinished || isPartial || isLastWatched ? 1.4 : 1,
              duration: const Duration(seconds: 8),
              backgroundColor: const Color(0xFF141414),
              child: ListTile(
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => StreamListPage(
                        movieName:
                            '${widget.movieName} · S$_currentSeasonNumber E$episodeNumber',
                        poster: image.isEmpty ? widget.poster : image,
                        year: widget.year,
                        tmdbId: widget.tmdbId,
                        isSeries: true,
                        seriesEpisodeKey:
                            '$_currentSeasonNumber:$episodeNumber',
                      ),
                    ),
                  );
                  if (mounted) await _loadLastWatchedEpisode();
                },
                leading: SizedBox(
                  width: 64,
                  height: 46,
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: Container(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(6),
                            color: const Color(0xFF1A1A1A),
                            border: Border.all(
                              color: accent.withValues(alpha: 0.65),
                              width: isFinished || isPartial ? 1.4 : 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: image.isEmpty
                              ? const Center(
                                  child: Icon(Icons.tv,
                                      color: Colors.white24, size: 20),
                                )
                              : Image.network(image,
                                  fit: BoxFit.cover,
                                  errorBuilder: (c, e, s) => const Center(
                                        child: Icon(Icons.tv,
                                            color: Colors.white24, size: 20),
                                      )),
                        ),
                      ),
                      if (h != null && progress > 0)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: ClipRRect(
                            borderRadius: const BorderRadius.vertical(
                                bottom: Radius.circular(5)),
                            child: LinearProgressIndicator(
                              value: progress,
                              minHeight: 3.5,
                              backgroundColor: Colors.black54,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                  isFinished ? green : magenta),
                            ),
                          ),
                        ),
                      if (isLastWatched)
                        Positioned(
                          top: 2,
                          right: 2,
                          child: Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: green,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: green.withValues(alpha: 0.6),
                                  blurRadius: 6,
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                title: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: isFinished || isPartial || isLastWatched
                        ? accent
                        : Colors.white,
                    fontSize: 14,
                    fontWeight:
                        isLastWatched ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 3),
                  child: Row(
                    children: [
                      if (isFinished)
                        const Padding(
                          padding: EdgeInsets.only(right: 5),
                          child: Icon(Icons.check_circle,
                              color: green, size: 13),
                        )
                      else if (isPartial)
                        const Padding(
                          padding: EdgeInsets.only(right: 5),
                          child: Icon(Icons.play_circle_outline,
                              color: magenta, size: 13),
                        ),
                      Expanded(
                        child: Text(
                          statusText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: accent.withValues(alpha: 0.85),
                            fontSize: 11.5,
                            fontWeight: isLastWatched
                                ? FontWeight.bold
                                : FontWeight.normal,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                trailing: Icon(
                  isFinished
                      ? Icons.replay_rounded
                      : Icons.play_arrow_rounded,
                  color: accent,
                  size: 24,
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// Recarga la lista de episodios de la temporada actual.
  Future<void> _refreshEpisodes() async {
    if (_imdbId == null) return;
    await _loadEpisodes(_currentSeasonNumber);
  }

  Widget _buildStreamsSection(List<InstalledAddon> addons) {
    final streams = _streamsByEpisode[_activeEpisodeNumber ?? 0] ?? [];

    // Agrupar por fuente para tabs Torrentio / Latam / Otros
    final epKey = _activeEpisodeNumber ?? 0;
    Map<String, List<TorrentStream>> grouped = _groupedBySource[epKey] ?? {};
    if (grouped.isEmpty) {
      // Fallback: clasificar on-the-fly si no hay agrupación previa
      grouped = <String, List<TorrentStream>>{'torrentio': <TorrentStream>[], 'latam': <TorrentStream>[], 'otros': <TorrentStream>[]};
      for (final s in streams) {
        if (_isLatamStream(s)) {
          grouped['latam']!.add(s);
        } else if (s.infoHash != null && s.infoHash!.isNotEmpty) {
          grouped['torrentio']!.add(s);
        } else {
          grouped['otros']!.add(s);
        }
      }
    }
    final torrentio = [...(grouped['torrentio'] ?? <TorrentStream>[])]..sort((a, b) => (b.seeders ?? 0).compareTo(a.seeders ?? 0));
    final latam = [...(grouped['latam'] ?? <TorrentStream>[])]..sort((a, b) => (b.seeders ?? 0).compareTo(a.seeders ?? 0));

    // Cantidad de la tab K7MOVIE (enlaces del catálogo Supabase).
    final int k7Count = widget.isSeries
        ? _k7EpisodeUrls.length
        : _k7MovieOptions.length;

    Widget buildList(List<TorrentStream> list, String emptyMsg,
        {bool latam = false}) {
      if (_loadingStreams) {
        return _buildBodyMessage(
          const CircularProgressIndicator(color: Color(0xFF00A3FF)),
        );
      }
      if (_streamsError != null) {
        return _buildBodyMessage(
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(_streamsError!,
                style: const TextStyle(color: Colors.redAccent),
                textAlign: TextAlign.center),
          ),
        );
      }
      if (latam && _latamAccessInvalid && list.isEmpty) {
        return _buildLatamAccessNotice();
      }
      if (list.isEmpty) {
        // Sin addons: CTA para instalar; con addons pero sin resultados:
        // mensaje de la fuente.
        if (addons.isEmpty) return _buildNoAddonsCta();
        return _buildBodyMessage(
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(emptyMsg, style: const TextStyle(color: Colors.white38), textAlign: TextAlign.center),
          ),
        );
      }
      return RefreshIndicator(
        color: const Color(0xFF00A3FF),
        backgroundColor: const Color(0xFF141414),
        onRefresh: _refreshStreams,
        child: ListView.builder(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
          itemCount: list.length,
          itemBuilder: (context, index) => _buildStreamTile(list[index]),
        ),
      );
    }

    return Column(
      children: [
        Material(
          color: const Color(0xFF0A0A0A),
          child: TabBar(
            controller: _sourceTabController,
            labelColor: const Color(0xFF00A3FF),
            unselectedLabelColor: Colors.white54,
            indicatorColor: const Color(0xFF00A3FF),
            indicatorWeight: 2,
            labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
            tabs: [
              const Tab(text: 'Tráiler'),
              Tab(text: 'Torrentio (${torrentio.length})'),
              Tab(text: 'Latam (${latam.length})'),
              Tab(text: 'K7MOVIE ($k7Count)'),
            ],
          ),
        ),
        const Divider(height: 1, color: Colors.white10),
        Expanded(
          child: TabBarView(
            controller: _sourceTabController,
            children: [
              _buildTrailerTab(),
              buildList(torrentio, 'Sin enlaces de Torrentio.'),
              buildList(latam, 'Sin enlaces de Latam.', latam: true),
              _buildK7MovieTab(),
            ],
          ),
        ),
      ],
    );
  }

  /// Tab K7MOVIE: enlaces guardados en Supabase para este mismo título.
  Widget _buildK7MovieTab() {
    if (_k7Loading) {
      return _buildBodyMessage(
        const CircularProgressIndicator(color: Color(0xFF00A3FF)),
      );
    }
    final bool hasMatch =
        widget.isSeries ? _k7SeriesId != null : _k7Movie != null;
    if (!hasMatch) {
      return _k7Empty('Este título no está guardado en el catálogo K7MOVIE.');
    }
    if (widget.isSeries) {
      if (_k7EpisodeUrls.isEmpty) {
        return _k7Empty(widget.seriesEpisodeKey == null
            ? 'Entra a un capítulo para ver sus enlaces de K7MOVIE.'
            : 'Este capítulo no tiene enlaces guardados en K7MOVIE.');
      }
      return ListView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
        itemCount: _k7EpisodeUrls.length,
        itemBuilder: (context, index) {
          final eUrl = _k7EpisodeUrls[index];
          SeriesOption? option;
          for (final o in _k7SeriesOptions) {
            if (o.id == eUrl.optionId) {
              option = o;
              break;
            }
          }
          if (option == null && _k7SeriesOptions.isNotEmpty) {
            option = _k7SeriesOptions.first;
          }
          return _buildK7Card(
            index: index,
            serverImagePath: option?.serverImagePath ?? '',
            resolution: eUrl.quality ?? option?.resolution ?? 'Auto',
            language: option?.language,
            onTap: () => _playK7EpisodeUrl(eUrl),
            onCast: () => _castK7EpisodeUrl(eUrl),
          );
        },
      );
    }
    if (_k7MovieOptions.isEmpty) {
      return _k7Empty(
          'Esta película no tiene enlaces guardados en K7MOVIE.');
    }
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
      itemCount: _k7MovieOptions.length,
      itemBuilder: (context, index) {
        final option = _k7MovieOptions[index];
        return _buildK7Card(
          index: index,
          serverImagePath: option.serverImagePath,
          resolution: option.resolution,
          language: option.language,
          onTap: () => _playK7MovieOption(option),
          onCast: () => _castK7MovieOption(option),
        );
      },
    );
  }

  Widget _k7Empty(String message) {
    return _buildBodyMessage(
      Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.movie_filter_outlined,
                color: Colors.white24, size: 48),
            const SizedBox(height: 16),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white38),
            ),
          ],
        ),
      ),
    );
  }

  /// Card de servidor guardado en K7MOVIE (mismo estilo que las películas
  /// guardadas: tocar abre el reproductor, que extrae el enlace).
  Widget _buildK7Card({
    required int index,
    required String serverImagePath,
    required String resolution,
    required String? language,
    required VoidCallback onTap,
    required VoidCallback onCast,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(1),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: LinearGradient(
            colors: [
              Colors.blue.withValues(alpha: 0.6),
              Colors.purple.withValues(alpha: 0.6),
              Colors.blue.withValues(alpha: 0.6),
              Colors.purple.withValues(alpha: 0.6),
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFF0D031A),
            borderRadius: BorderRadius.circular(15),
          ),
          child: Row(
            children: [
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: Colors.blue.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: serverImagePath.startsWith('http')
                      ? Image.network(
                          serverImagePath,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const Icon(
                              Icons.dns,
                              color: Colors.blue,
                              size: 18),
                        )
                      : const Icon(Icons.dns, color: Colors.blue, size: 18),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Servidor ${index + 1}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Calidad: $resolution',
                      style: const TextStyle(
                          color: Colors.white54, fontSize: 12),
                    ),
                  ],
                ),
              ),
              if (language != null && language.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(right: 12),
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white10),
                  ),
                  child: ClipOval(
                    child: Image.asset(
                      language == 'Latino'
                          ? 'assets/images/flags/latino.png'
                          : language == 'Castellano'
                              ? 'assets/images/flags/castellano.png'
                              : language == 'Japonés'
                                  ? 'assets/images/flags/japones.png'
                                  : 'assets/images/flags/ingles.png',
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => const Icon(
                          Icons.language,
                          color: Colors.white54,
                          size: 16),
                    ),
                  ),
                ),
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: const Color(0xFF00FF87).withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: IconButton(
                  padding: EdgeInsets.zero,
                  iconSize: 20,
                  tooltip: 'Transmitir',
                  onPressed: onCast,
                  icon: const Icon(Icons.cast_rounded,
                      color: Color(0xFF00FF87)),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: const Color(0xFF00A3FF).withValues(alpha: 0.1),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.play_arrow_rounded,
                    color: Color(0xFF00A3FF), size: 26),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Cuarta tab: tráiler (YouTube embebido) + dirección y elenco con fotos (TMDB).
Widget _buildTrailerTab() {
    if (_loadingTrailer) {
      return _buildBodyMessage(
        const CircularProgressIndicator(color: Color(0xFF00A3FF)),
      );
    }
    return SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_trailer != null && _ytController != null) ...[
            SizedBox(
              width: double.infinity,
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: YoutubePlayer(
                  controller: _ytController!,
                  autoHideDuration: const Duration(seconds: 3),
                ),
              ),
            ),
          ] else if (_trailer == null) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: const Color(0xFF141414),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white10),
              ),
              child: const Text(
                'No se encontró tráiler para este título.',
                style: TextStyle(color: Colors.white38),
                textAlign: TextAlign.center,
              ),
            ),
          ],
          if (_director != null) ...[
            const SizedBox(height: 20),
            _buildTrailerSectionTitle('DIRECCIÓN'),
            const SizedBox(height: 10),
            Row(
              children: [
                _buildPersonPhoto(_director!['photo'], size: 64),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _director!['name'] ?? 'Desconocido',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      const Text(
                        'Director',
                        style: TextStyle(
                            color: Color(0xFF00A3FF), fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
          if (_cast.isNotEmpty) ...[
            const SizedBox(height: 20),
            _buildTrailerSectionTitle('ELENCO'),
            const SizedBox(height: 10),
            SizedBox(
              height: 168,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: _cast.length,
                itemBuilder: (context, index) {
                  final c = _cast[index];
                  return Container(
                    width: 92,
                    margin: const EdgeInsets.only(right: 12),
                    child: Column(
                      children: [
                        _buildPersonPhoto(c['photo'], size: 80),
                        const SizedBox(height: 6),
                        Text(
                          c['name'] ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white, fontSize: 12),
                        ),
                        Text(
                          c['character'] ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white38, fontSize: 11),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
          if (_tmdbRecommendations.isNotEmpty) ...[
            const SizedBox(height: 20),
            _buildTrailerSectionTitle('RECOMENDADAS'),
            const SizedBox(height: 10),
            SizedBox(
              height: 244,
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                itemCount: _tmdbRecommendations.length,
                itemBuilder: (context, index) =>
                    _buildRecommendationCard(_tmdbRecommendations[index]),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Card de póster de las RECOMENDADAS de TMDB (tab Tráiler). Tocarla abre
  /// la página inteligente de ese título (película o serie).
  Widget _buildRecommendationCard(Map<String, dynamic> rec) {
    final name = rec['name'] as String? ?? '';
    final poster = rec['poster'] as String? ?? '';
    final year = rec['year'] as String? ?? '';
    final rating = (rec['rating'] as num?)?.toDouble() ?? 0.0;
    final isSeries = rec['isSeries'] as bool? ?? false;

    return GestureDetector(
      onTap: () {
        if ((rec['id'] as String? ?? '').isEmpty) return;
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => StreamListPage(
              movieName: name,
              poster: poster,
              tmdbId: rec['id'] as String,
              isSeries: isSeries,
            ),
          ),
        );
      },
      child: Container(
        width: 118,
        margin: const EdgeInsets.only(right: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: EnergyFlowBorder(
                borderRadius: 10,
                borderWidth: 1.2,
                backgroundColor: const Color(0xFF141414),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(9),
                  child: poster.isEmpty
                      ? const Center(
                          child: Icon(Icons.movie,
                              color: Colors.white24, size: 28),
                        )
                      : Image.network(
                          poster,
                          width: double.infinity,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const Center(
                            child: Icon(Icons.movie,
                                color: Colors.white24, size: 28),
                          ),
                        ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
            Row(
              children: [
                if (year.isNotEmpty) ...[
                  Text(year,
                      style:
                          const TextStyle(color: Colors.white38, fontSize: 11)),
                  const SizedBox(width: 6),
                ],
                const Icon(Icons.star_rounded,
                    color: Color(0xFFFFC107), size: 13),
                const SizedBox(width: 2),
                Text(
                  rating.toStringAsFixed(1),
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTrailerSectionTitle(String title) {
    return Row(
      children: [
        Container(
          width: 3,
          height: 18,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFF00A3FF), Color(0xFFD400FF)],
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
            ),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          title,
          style: const TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w900,
            letterSpacing: 1.5,
            color: Colors.white,
          ),
        ),
      ],
    );
  }

  Widget _buildPersonPhoto(String? url, {required double size}) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: const Color(0xFF1A1A1A),
        border: Border.all(color: Colors.white10),
      ),
      clipBehavior: Clip.antiAlias,
      child: (url == null || url.isEmpty)
          ? const Icon(Icons.person, color: Colors.white24, size: 32)
          : Image.network(
              url,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(
                  Icons.person, color: Colors.white24, size: 32),
            ),
    );
  }

  /// Tarjeta preview del tráiler con miniatura de YouTube.
  /// Vuelve a cargar los streams (refresh con pull-to-refresh).
  Future<void> _refreshStreams() async {
    if (_imdbId == null) return;
    if (widget.isEpisodeMode) {
      await _loadEpisodeStreams();
    } else if (widget.isSeries) {
      final ep = _activeEpisodeNumber ?? 1;
      await _loadStreams('series', '$_imdbId:$_currentSeasonNumber:$ep');
    } else {
      await _loadStreams('movie', _imdbId!);
    }
  }

  Widget _buildStreamTile(TorrentStream stream) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: EnergyFlowBorder(
        borderRadius: 12,
        borderWidth: 1,
        duration: const Duration(seconds: 8),
        backgroundColor: const Color(0xFF141414),
        child: ListTile(
          leading: Icon(
            stream.isDebrid
                ? Icons.verified_user_outlined
                : Icons.link_outlined,
            color: stream.isDebrid
                ? const Color(0xFF00FF87)
                : Colors.white38,
          ),
          title: Row(
            children: [
              Flexible(
                child: Text(
                  stream.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
              ),
            ],
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (stream.flags.isNotEmpty || stream.language != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Row(
                      children: [
                        if (stream.flags.isNotEmpty) ...[
                          Flexible(
                            child: Text(
                              stream.flags.join(' '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 14),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        if (stream.language != null)
                          Flexible(
                            child: Text(
                              stream.language!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: Colors.white70, fontSize: 12),
                            ),
                          ),
                      ],
                    ),
                  ),
                if (stream.seeders != null || stream.meta.isNotEmpty)
                  Wrap(
                    spacing: 12,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (stream.seeders != null)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              stream.seeders! > 0
                                  ? Icons.person
                                  : Icons.person_off,
                              size: 14,
                              color: stream.seeders! > 0
                                  ? const Color(0xFF00FF87)
                                  : const Color(0xFFFF6B6B),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '${stream.seeders}',
                              style: TextStyle(
                                color: stream.seeders! > 0
                                    ? const Color(0xFF00FF87)
                                    : const Color(0xFFFF6B6B),
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      if (stream.meta.isNotEmpty)
                        Text(stream.meta,
                            style: const TextStyle(
                                color: Colors.white54, fontSize: 12)),
                    ],
                  ),
              ],
            ),
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_canPlay(stream))
                Tooltip(
                  message: 'Transmitir por Web Video Caster',
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    icon: const Icon(
                      Icons.cast,
                      color: Color(0xFFFFFFFF),
                    ),
                    onPressed: () => _launchWvcCast(stream),
                  ),
                ),
              if ((stream.infoHash != null && stream.infoHash!.isNotEmpty) ||
                  (stream.url != null && stream.url!.isNotEmpty))
                Tooltip(
                  message: 'Descargar a Descargas/K7-MOVIE',
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    icon: const Icon(
                      Icons.download,
                      color: Color(0xFF00FF87),
                    ),
                    onPressed: () => _downloadFull(stream),
                  ),
                ),
              const SizedBox(width: 12),
              _canPlay(stream)
                  ? const Icon(Icons.play_circle_fill,
                      color: Color(0xFF00A3FF))
                  : const Icon(Icons.downloading, color: Colors.white24),
            ],
          ),
          onTap: () => _play(stream),
        ),
      ),
    );
  }

  bool _canPlay(TorrentStream stream) =>
      (stream.url != null && stream.url!.isNotEmpty) ||
      (stream.infoHash != null && stream.infoHash!.isNotEmpty);

  TorrentStreamingHandle? _activeWvcHandle;

  /// "Transmitir por Web Video Caster": descarga el torrent hasta ~10%, obtiene
  /// la URL del stream HTTP y la abre en Web Video Caster, siguiendo la
  /// descarga en 2º plano mientras tanto.
  Future<void> _launchWvcCast(TorrentStream stream) async {
    // Si es un torrente (infoHash), SIEMPRE descargar el archivo completo a
    // disco primero (startStreaming espera al 100%) y transmitir ese `file://`.
    // Ignoramos `stream.url` para torrents: transmitir una URL/HTTP parcial o
    // un proxy sin el archivo completo falla en Web Video Caster.
    final isTorrent =
        stream.infoHash != null && stream.infoHash!.isNotEmpty;
    if (!isTorrent && (stream.url == null || stream.url!.isEmpty)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Este enlace no se puede transmitir (falta infohash).'),
        ),
      );
      return;
    }

    // Anuncio recompensado ANTES de transmitir, tanto para torrents como para
    // streams http directos (Addon Latam / otros): desbloquea la acción.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: widget.tmdbId,
      mediaType: widget.isSeries ? 'series' : 'movie',
    );
    if (!adOk || !mounted) return;

    String? url;
    TorrentStreamingHandle? handle;

    if (isTorrent) {
      final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
      );
      try {
        handle = await TorrentStreamingService.instance.startStreaming(
          infoHash: stream.infoHash!,
          fileIndex: stream.fileIdx,
          knownSizeBytes: stream.sizeBytes,
          progressToReport: progressNotifier,
          resumeFromCache: true,
        );
        final TorrentStreamingHandle h = handle;
        // WVC es una app externa y NO puede leer rutas privadas file:// de
        // nuestra sandbox. Servimos el archivo COMPLETO por HTTP (localhost)
        // vía MediaProxyService, igual que hace el cross-cast de descargas.
        final rawPath = h.session.localPath.replaceFirst('file://', '');
        await MediaProxyService().start();
        final fileId = rawPath.hashCode.abs().toString();
        MediaProxyService().registerLocalFile(fileId, rawPath);
        url = 'http://127.0.0.1:${MediaProxyService().port}/local/$fileId.mkv';
        _activeWvcHandle = h;
        h.progress.addListener(() {
          progressNotifier.value = h.progress.value;
        });
        if (mounted) Navigator.of(context, rootNavigator: true).pop();
        // Mantener el stream vivo mientras WVC reproduce.
        await ForegroundService.start(
          title: 'Transmitiendo a Web Video Caster',
          text: 'Manteniendo la descarga del torrent',
        );
      } catch (e) {
        print('TORRENT_DBG: _launchWvcCast startStreaming FALLÓ: $e');
        if (e is TorrentReleasedException) return;
        if (mounted) {
          Navigator.of(context, rootNavigator: true).pop();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('No se pudo transmitir el torrent: $e')),
          );
        }
        return;
      }
    } else {
      url = stream.url;
    }

    final videoUrl = url;
    if (videoUrl == null || videoUrl.isEmpty) return;
    await _openInWebVideoCaster(videoUrl, stream.title);
  }

  Future<void> _openInWebVideoCaster(String videoUrl, String title) async {
    // Esquema de URL oficial de Web Video Caster (instantbits).
    try {
      final encodedUrl = Uri.encodeComponent(videoUrl);
      final encodedTitle = Uri.encodeComponent(title);
      final Uri wvcSchemeUri = Uri.parse(
        'wvc-x-callback://open?url=$encodedUrl&title=$encodedTitle',
      );
      final bool launchedScheme = await launchUrl(
        wvcSchemeUri,
        mode: LaunchMode.externalApplication,
      );
      if (launchedScheme) return;
    } catch (_) {}

    try {
      final intent = AndroidIntent(
        action: 'android.intent.action.VIEW',
        data: videoUrl,
        package: 'com.instantbits.cast.webvideo',
        arguments: {'title': title, 'secure_uri': true},
      );
      await intent.launch();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'No se pudo abrir Web Video Caster. Instálala desde la Play Store.',
            ),
          ),
        );
      }
    }
  }

  /// Aviso accionable cuando Addon Latam rechaza el token instalado.
  Widget _buildLatamAccessNotice() {
    return _buildBodyMessage(
      Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.lock_outline,
                color: Color(0xFFFFC107), size: 52),
            const SizedBox(height: 16),
            const Text(
              'Tu enlace de Addon Latam no es válido o expiró',
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Inicia sesión en la página de Addon Latam, copia tu nueva URL '
              'del addon y vuelve a instalarla desde Addons.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white54, fontSize: 13, height: 1.4),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF00A3FF)),
              onPressed: _openAddonLatamPanel,
              icon: const Icon(Icons.open_in_new, size: 18),
              label: const Text('Iniciar sesión / copiar URL'),
            ),
            const SizedBox(height: 6),
            TextButton.icon(
              onPressed: _openAddons,
              icon: const Icon(Icons.extension,
                  size: 18, color: Colors.white70),
              label: const Text(
                'Ir a Addons a reinstalarla',
                style: TextStyle(color: Colors.white70),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openAddonLatamPanel() async {
    try {
      await launchUrl(
        Uri.parse('https://addonlatampagina.duckdns.org/panel'),
        mode: LaunchMode.externalApplication,
      );
    } catch (_) {}
  }

  Future<void> _openAddons() async {
    String addonKey() => (ref.read(addonsProvider).valueOrNull ?? [])
        .map((a) => a.id)
        .join(',');
    final before = addonKey();
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const AddonsManagerPage()),
    );
    if (!mounted) return;
    // Si cambió el conjunto de addons (instaló, reconfiguró o quitó alguno),
    // recargar los enlaces para mostrar los resultados nuevos.
    if (addonKey() != before) {
      if (widget.isSeries && !widget.isEpisodeMode) return;
      await _refreshStreams();
    }
  }

  /// Muestra la sinopsis de la película/serie (metadatos de TMDB).
  void _showSynopsis() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
          child: EnergyFlowBorder(
            borderRadius: 20,
            borderWidth: 1.8,
            duration: const Duration(seconds: 8),
            backgroundColor: const Color(0xFF101010),
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        widget.movieName,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 18,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx),
                      icon: const Icon(Icons.close, color: Colors.white54),
                    ),
                  ],
                ),
                if (_rating != null && _rating! > 0) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      const Icon(Icons.star_rounded,
                          color: Colors.amber, size: 18),
                      const SizedBox(width: 4),
                      Text(
                        '${_rating!.toStringAsFixed(1)} / 10',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _overview ?? 'Sin sinopsis disponible.',
                    maxLines: 12,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 15,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Descarga el torrent COMPLETO a `Descargas/K7-MOVIE/<película>/`.
  /// Si el enlace es un stream http directo (Addon Latam / sin infohash),
  /// lo descarga con un DownloadTask normal a la misma carpeta pública.
  Future<void> _downloadFull(TorrentStream stream) async {
    if ((stream.infoHash == null || stream.infoHash!.isEmpty) &&
        (stream.url == null || stream.url!.isEmpty)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Este enlace no se puede descargar (falta URL).'),
        ),
      );
      return;
    }

    // Stream http directo (Addon Latam): descarga HTTP normal.
    if (stream.infoHash == null || stream.infoHash!.isEmpty) {
      await _downloadDirectHttp(stream);
      return;
    }
    if (!mounted) return;

    // Anuncio recompensado ANTES de empezar la descarga completa del torrent.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: widget.tmdbId,
      mediaType: widget.isSeries ? 'series' : 'movie',
    );
    if (!adOk || !mounted) return;

    final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);
    // Dialog de progreso no cancelable (descarga completa hasta el 100%).
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
    );
    print('TORRENT_DBG: _downloadFull infohash=${stream.infoHash} movie=${widget.movieName}');
    try {
      final dest = await TorrentStreamingService.instance.downloadComplete(
        infoHash: stream.infoHash!,
        movieName: widget.movieName,
        knownSizeBytes: stream.sizeBytes,
        onProgress: (p) => progressNotifier.value = p,
      );
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Descargado en: $dest'),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    } catch (e) {
      print('TORRENT_DBG: _downloadFull FALLÓ: $e');
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo descargar el torrent: $e')),
        );
      }
    }
  }

  /// Descarga un stream HTTP directo (Addon Latam / debrid) mediante
  /// `DownloadTask` → `Downloads/K7-MOVIE/`. Misma infraestructura que
  /// las descargas normales de película (background_downloader + shared storage).
  Future<void> _downloadDirectHttp(TorrentStream stream) async {
    final url = stream.url;
    if (url == null || url.isEmpty) return;
    if (!mounted) return;

    // Anuncio recompensado (mismo gate que torrent descarga).
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: widget.tmdbId,
      mediaType: widget.isSeries ? 'series' : 'movie',
    );
    if (!adOk || !mounted) return;

    // Headers mínimos para CDNs que validan Referer/UA.
    final referer = Uri.parse(url).origin;
    final headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36',
      'Referer': referer,
      'Origin': referer,
      'Accept': '*/*',
    };

    final displayName = widget.isSeries && _activeEpisodeNumber != null
        ? '${widget.movieName} S${_currentSeasonNumber}E$_activeEpisodeNumber'
        : widget.movieName;
    final task = DownloadTask(
      id: const Uuid().v4(),
      movieId: widget.tmdbId,
      movieName: displayName,
      imagePath: widget.poster,
      videoUrl: url,
      resolution: stream.quality ?? 'Auto',
      status: DownloadStatus.pending,
      createdAt: DateTime.now(),
      headers: headers,
      isSeries: widget.isSeries,
      seasonNumber: widget.isSeries ? _currentSeasonNumber : null,
      episodeNumber: _activeEpisodeNumber,
    );

    try {
      ref.read(downloadsListProvider.notifier).addDownload(task);
    } catch (e) {
      print('❌ [DL_DIRECT] addDownload error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error al iniciar descarga: $e')),
        );
      }
      return;
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Iniciando descarga en Descargas/K7-MOVIE...'),
          backgroundColor: Colors.green,
        ),
      );
    }
  }
}

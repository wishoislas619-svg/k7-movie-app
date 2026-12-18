import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'dart:async';
import 'dart:io';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:movie_app/features/movies/presentation/providers/movie_provider.dart';
import 'package:movie_app/features/movies/presentation/providers/category_provider.dart';
import 'package:movie_app/features/movies/domain/entities/movie.dart';
import 'package:movie_app/features/movies/domain/entities/category.dart';
import 'package:movie_app/features/movies/presentation/pages/movie_details_page.dart';
import 'package:movie_app/features/movies/presentation/pages/category_page.dart';
import 'package:movie_app/core/constants/app_constants.dart';
import 'package:movie_app/core/services/ad_gate.dart';
import 'package:movie_app/features/auth/presentation/providers/auth_provider.dart';
import 'package:movie_app/shared/widgets/marquee_text.dart';
import 'package:movie_app/features/movies/presentation/pages/downloads_page.dart';
import 'package:movie_app/features/series/presentation/pages/series_grid_page.dart';
import 'package:movie_app/features/tv/presentation/pages/tv_channels_page.dart';
import 'package:movie_app/features/auth/presentation/pages/profile_page.dart';
import 'package:movie_app/features/movies/presentation/providers/history_provider.dart';
import 'package:movie_app/features/movies/domain/entities/watch_history.dart';
import 'package:movie_app/features/series/domain/entities/series.dart';
import 'package:movie_app/features/series/domain/entities/episode.dart';
import 'package:movie_app/features/series/presentation/pages/series_details_page.dart';
import 'package:movie_app/features/movies/presentation/pages/history_view_all_page.dart';
import 'package:movie_app/features/series/presentation/providers/series_provider.dart';
import 'package:movie_app/features/player/presentation/pages/video_player_page.dart';
import 'package:movie_app/features/cast/presentation/widgets/cast_button.dart';
import 'package:movie_app/features/cast/services/media_proxy_service.dart';
import 'package:movie_app/core/services/foreground_service.dart';
import 'package:movie_app/providers.dart';
import 'package:movie_app/shared/widgets/energy_flow_border.dart';
import 'package:movie_app/shared/widgets/tv_focus_wrapper.dart';
import 'package:movie_app/shared/utils/responsive_layout.dart';
import 'package:movie_app/shared/widgets/vip_promo_widgets.dart';
import 'package:movie_app/core/services/vip_promo_service.dart';
import 'package:movie_app/core/services/tmdb_service.dart';
import 'package:movie_app/core/services/storage_service.dart';
import 'package:movie_app/features/addons/presentation/pages/addons_manager_page.dart';
import 'package:movie_app/features/addons/presentation/pages/smart_search_page.dart';
import 'package:movie_app/features/addons/presentation/pages/stream_list_page.dart';
import 'package:movie_app/features/addons/data/datasources/torrent_streaming_service.dart';
import 'package:movie_app/features/addons/domain/entities/torrent_stream.dart';
import 'package:movie_app/features/addons/presentation/providers/addons_provider.dart';
import 'package:movie_app/shared/widgets/torrent_loading_dialog.dart';

class MovieGridPage extends ConsumerStatefulWidget {
  const MovieGridPage({super.key});

  @override
  ConsumerState<MovieGridPage> createState() => _MovieGridPageState();
}

class _MovieGridPageState extends ConsumerState<MovieGridPage>
    with SingleTickerProviderStateMixin {
  final PageController _carouselController = PageController();
  final PageController _pageController = PageController();
  late final AnimationController _navController;

  Future<void> _loadSmartSections() async {
    final results = await Future.wait([
      TmdbService.getNowPlayingMovies(),
      TmdbService.getTopRatedMovies(),
      TmdbService.getClassicMoviesByGenre('28'),
      TmdbService.getClassicMoviesByGenre('27'),
    ]);
    if (mounted) {
      setState(() {
        _premieres = results[0];
        _topRated = results[1];
        _actionClassics = results[2];
        _horrorClassics = results[3];
      });
    }
  }
  int _currentCarouselPage = 0;
  int _currentTabIndex = 0;
  String? _selectedCategoryFilter;
  bool _isSearching = false;
  String _searchQuery = "";
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;
  static bool _batteryDialogShown = false;
  static bool _vipPromoShown = false;
  // Torrents cuyo startStreaming ya está en curso (por mediaId) para evitar
  // que un segundo tap re-resuelva el MISMO torrent, aborte el primero
  // mostrando un diálogo zumbante y lance "Unhandled Exception: Torrent
  // desaparecido" en el _waitForMetadata de la primera espera.
  final Set<String> _pendingTorrentInit = {};
  // Secciones inteligentes TMDB (van directo a enlaces, no a detalles).
  List<Map<String, dynamic>> _premieres = [];
  List<Map<String, dynamic>> _topRated = [];
  List<Map<String, dynamic>> _actionClassics = [];
  List<Map<String, dynamic>> _horrorClassics = [];

  @override
  void initState() {
    super.initState();
    // No necesitamos retrasar aquí, el build se encargará cuando los datos lleguen
    _loadSmartSections();
    _navController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 8),
    )..repeat();
  }

  @override
  void dispose() {
    _navController.dispose();
    _searchDebounce?.cancel();
    _searchController.dispose();
    _carouselController.dispose();
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Modo lite: se oculta TV en vivo → quedan 4 pantallas. La lista de
    // páginas y la del nav comparten orden e índices.
    final tabPages = <Widget>[
      RepaintBoundary(child: _buildMoviesView()),
      const RepaintBoundary(child: SeriesGridPage()),
      if (!AppConfig.liteMode)
        const RepaintBoundary(child: TvChannelsPage()),
      const RepaintBoundary(child: DownloadsPage()),
      const RepaintBoundary(child: ProfilePage()),
    ];
    return Scaffold(
      resizeToAvoidBottomInset: false,
      backgroundColor: Colors.black,
      body: PageView(
        controller: _pageController,
        onPageChanged: (index) {
          setState(() => _currentTabIndex = index);
        },
        physics: const ClampingScrollPhysics(),
        children: tabPages,
      ),
      bottomNavigationBar: _buildBottomNav(),
    );
  }

  Widget _buildMoviesView() {
    final moviesAsync = ref.watch(moviesProvider);
    final categoriesAsync = ref.watch(categoriesProvider);

    return moviesAsync.when(
      data: (allMovies) {
        // Ejecutar el aviso de batería una sola vez cuando hay datos
        if (!_batteryDialogShown) {
          _batteryDialogShown = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _showBatteryOptimizationDialog(context);
          });
        }
        if (!_vipPromoShown) {
          _vipPromoShown = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _showInitialVipPromoIfNeeded(context);
          });
        }

        // Filtering logic
        var filteredMovies = allMovies;
        if (_selectedCategoryFilter != null) {
          filteredMovies = allMovies
              .where((m) => m.categoryId == _selectedCategoryFilter)
              .toList();
        }
        if (_searchQuery.isNotEmpty) {
          filteredMovies = filteredMovies
              .where(
                (m) =>
                    m.name.toLowerCase().contains(_searchQuery.toLowerCase()),
              )
              .toList();
        }

        final popularMovies = filteredMovies.where((m) => m.isPopular).toList();

        return categoriesAsync.when(
          data: (categories) {
            return Scaffold(
              backgroundColor: Colors.black,
              body: Stack(
              children: [
                RefreshIndicator(
                  onRefresh: () async {
                    await ref.read(moviesProvider.notifier).loadMovies();
                    await ref
                        .read(categoriesProvider.notifier)
                        .loadCategories();
                    await _loadSmartSections();
                  },
                  color: const Color(0xFF00A3FF),
                  backgroundColor: const Color(0xFF1A1A1A),
                  child: CustomScrollView(
                    slivers: [
                      _buildHeader(categories),
                      if (_isSearching)
                        SliverToBoxAdapter(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 8,
                            ),
                            child: TextField(
                              controller: _searchController,
                              autofocus: true,
                              autocorrect: false,
                              enableSuggestions: false,
                              textInputAction: TextInputAction.search,
                              style: const TextStyle(color: Colors.white),
                              decoration: InputDecoration(
                                hintText: 'Buscar películas...',
                                hintStyle: const TextStyle(
                                  color: Colors.white38,
                                ),
                                prefixIcon: const Icon(
                                  Icons.search,
                                  color: Color(0xFF00A3FF),
                                ),
                                suffixIcon: IconButton(
                                  icon: const Icon(
                                    Icons.close,
                                    color: Colors.white70,
                                  ),
                                  onPressed: () {
                                    setState(() {
                                      _isSearching = false;
                                      _searchQuery = "";
                                      _searchController.clear();
                                    });
                                  },
                                ),
                                filled: true,
                                fillColor: Colors.white.withOpacity(0.05),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(12),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                              onChanged: (val) {
                                // Búsqueda LOCAL en la lista ya cargada. La
                                // setState va con debounce para no re-filtrar ni
                                // reconstruir todo el grid en cada tecla (eso
                                // causa el "se traba"). Se aplica una sola vez
                                // al dejar de escribir.
                                _searchDebounce?.cancel();
                                _searchDebounce = Timer(
                                  const Duration(milliseconds: 250),
                                  () {
                                    if (!mounted) return;
                                    setState(() => _searchQuery = val.trim());
                                  },
                                );
                              },
                            ),
                          ),
                        ),
                      if (popularMovies.isNotEmpty &&
                          !_isSearching &&
                          _selectedCategoryFilter == null)
                        SliverToBoxAdapter(
                          child: _buildCarousel(popularMovies, context),
                        ),
                      if (_isSearching || _selectedCategoryFilter != null)
                        // Grid perezoso (SliverGrid): solo construye los
                        // pósters visibles. El anterior GridView con
                        // shrinkWrap dentro del SliverList obligaba a construir
                        // y medir TODOS los resultados (cientos de Image.network)
                        // → con el teclado activo y cientos de resultados todo
                        // se realentizaba. SliverGrid construye de forma perezosa.
                        SliverPadding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 100),
                          sliver: SliverGrid(
                            gridDelegate:
                                SliverGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount:
                                      ResponsiveLayout.getGridCrossAxisCount(
                                        context,
                                      ),
                                  crossAxisSpacing: 12,
                                  mainAxisSpacing: 20,
                                  mainAxisExtent:
                                      ResponsiveLayout.getPosterHeight(
                                        context,
                                      ) +
                                      60,
                                ),
                            delegate: SliverChildBuilderDelegate(
                              (context, index) =>
                                  _buildMovieCard(
                                    context,
                                    filteredMovies[index],
                                  ),
                              childCount: filteredMovies.length,
                            ),
                          ),
                        )
                      else
                        SliverPadding(
                          padding: const EdgeInsets.only(top: 0, bottom: 100),
                          sliver: SliverList(
                            delegate: SliverChildListDelegate([
                              if (filteredMovies.isNotEmpty) ...[
                                ref
                                    .watch(historyProvider)
                                    .when(
                                      data: (history) {
                                        if (history.isEmpty)
                                          return const SizedBox.shrink();

                                        final Map<String, WatchHistory>
                                        uniqueHistory = {};
                                        for (var item in history) {
                                          // Clave por título+tipo: la misma
                                          // serie puede tener filas con el
                                          // tmdbId (pantalla inteligente) y
                                          // con el UUID del catálogo K7.
                                          final key =
                                              '${item.mediaType}|${item.title}'
                                                  .toLowerCase();
                                          if (!uniqueHistory.containsKey(
                                            key,
                                          )) {
                                            uniqueHistory[key] = item;
                                          }
                                        }

                                        return _buildHistorySection(
                                          context,
                                          uniqueHistory.values
                                              .take(20)
                                              .toList(),
                                        );
                                      },
                                      loading: () => const SizedBox.shrink(),
                                      error: (_, __) =>
                                          const SizedBox.shrink(),
                                    ),
                                if (_selectedCategoryFilter == null &&
                                    !_isSearching) ...[
                                  if (_premieres.isNotEmpty)
                                    _buildSmartSection(
                                      title: 'RECIÉN ESTRENADAS',
                                      items: _premieres,
                                    ),
                                  if (_topRated.isNotEmpty)
                                    _buildSmartSection(
                                      title: 'MEJOR VALORADAS',
                                      items: _topRated,
                                    ),
                                  if (_actionClassics.isNotEmpty)
                                    _buildSmartSection(
                                      title: 'CLÁSICAS DE ACCIÓN',
                                      items: _actionClassics,
                                    ),
                                  if (_horrorClassics.isNotEmpty)
                                    _buildSmartSection(
                                      title: 'CLÁSICAS DE TERROR',
                                      items: _horrorClassics,
                                    ),
                                ],
                                // Modo lite: se ocultan las secciones manuales de
                                // la base (Recién agregadas + categorías).
                                if (!AppConfig.liteMode)
                                  _buildMovieSection(
                                    context,
                                    'RECIÉN AGREGADAS',
                                    filteredMovies
                                        .where((m) => true)
                                        .toList()
                                      ..sort(
                                        (a, b) => b.createdAt
                                            .compareTo(a.createdAt),
                                      ),
                                    category: Category(
                                      id: 'recent',
                                      name: 'Recién agregadas',
                                    ),
                                  ),
                              ],
                              if (!AppConfig.liteMode)
                                ...categories.map((cat) {
                                  final catMovies = filteredMovies
                                      .where((m) => m.categoryId == cat.id)
                                      .toList();
                                  if (catMovies.isEmpty)
                                    return const SizedBox.shrink();
                                  return _buildMovieSection(
                                    context,
                                    cat.name.toUpperCase(),
                                    catMovies,
                                    category: cat,
                                  );
                                }),
                            ]),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              ),
              endDrawer: _buildOptionsDrawer(categories),
            );
          },
          loading: () => const Center(
            child: CircularProgressIndicator(color: Color(0xFF00A3FF)),
          ),
          error: (e, s) => Center(
            child: Text(
              'Error: $e',
              style: const TextStyle(color: Colors.white),
            ),
          ),
        );
      },
      loading: () => const Center(
        child: CircularProgressIndicator(color: Color(0xFF00A3FF)),
      ),
      error: (e, s) => Center(
        child: Text('Error: $e', style: const TextStyle(color: Colors.white)),
      ),
    );
  }

  Widget _buildHeader(List<Category> categories) {
    return SliverAppBar(
      backgroundColor: Colors.black.withOpacity(0.5),
      floating: true,
      elevation: 0,
      centerTitle: false,
      flexibleSpace: const SafeArea(
        child: SizedBox.shrink(),
      ),
      title: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          K7AppBarTitle(title: 'MOVIES'),
        ],
      ),
      actions: [
        // A la izquierda: buscador inteligente. El resto vive en el menú ⋮.
        IconButton(
          icon: const Icon(Icons.travel_explore, color: Color(0xFF00A3FF)),
          tooltip: 'Búsqueda inteligente',
          onPressed: () {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const SmartSearchPage(),
              ),
            );
          },
        ),
        Builder(
          builder: (ctx) => IconButton(
            icon: const Icon(Icons.more_vert, color: Colors.white70),
            tooltip: 'Opciones',
            onPressed: () => Scaffold.of(ctx).openEndDrawer(),
          ),
        ),
      ],
    );
  }

  /// Drawer lateral derecho: filtro de categorías, addons y buscador.
  Widget _buildOptionsDrawer(List<Category> categories) {
    return Drawer(
      backgroundColor: const Color(0xFF0A0A0A),
      // Drawer ancho (casi toda la pantalla) para que el desplegable
      // de categorías tenga el doble de espacio.
      width: MediaQuery.of(context).size.width * 0.88,
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            const Text(
              'OPCIONES',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
                letterSpacing: 2,
                fontSize: 15,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'Filtros y accesos',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            ),
            const SizedBox(height: 20),
            // Modo lite: sin selector de categorías manuales.
            if (!AppConfig.liteMode) ...[
              const Text(
                'Categoría',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              EnergyFlowBorder(
                borderRadius: 12,
                borderWidth: 1.2,
                backgroundColor: Colors.black,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String?>(
                    value: _selectedCategoryFilter,
                    isExpanded: true,
                    dropdownColor: Colors.black,
                    borderRadius: BorderRadius.circular(14),
                    icon: const Icon(
                      Icons.filter_list,
                      color: Color(0xFF00A3FF),
                    ),
                    menuMaxHeight: 320,
                    itemHeight: 64,
                    selectedItemBuilder: (BuildContext context) {
                      return [
                        const Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            'Todas',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: Colors.white),
                          ),
                        ),
                        ...categories.map(
                          (c) => Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              c.name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        ),
                      ];
                    },
                    items: [
                      const DropdownMenuItem(
                        value: null,
                        child: Text(
                          'Todas',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                      ...categories.map(
                        (c) => DropdownMenuItem(
                          value: c.id,
                          child: Text(
                            c.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                      ),
                    ],
                    onChanged: (val) =>
                        setState(() => _selectedCategoryFilter = val),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading:
                  const Icon(Icons.extension, color: Color(0xFF00A3FF)),
              title: const Text(
                'Configurar addons',
                style: TextStyle(color: Colors.white),
              ),
              onTap: () {
                Navigator.pop(context);
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => const AddonsManagerPage(),
                  ),
                );
              },
            ),
            // Modo lite: sin búsqueda local (los pósters usan el inteligente).
            if (!AppConfig.liteMode)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.search, color: Colors.white70),
                title: const Text(
                  'Buscar películas',
                  style: TextStyle(color: Colors.white),
                ),
                onTap: () {
                  Navigator.pop(context);
                  setState(() => _isSearching = true);
                },
              ),
            Consumer(
              builder: (context, ref, _) {
                final role =
                    ref.watch(authStateProvider)?.role ?? 'user';
                final isVip = role.toLowerCase() == 'uservip';
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: VipStarButton(role: role),
                  title: Text(
                    isVip ? 'VIP activo' : 'Hazte VIP',
                    style: const TextStyle(color: Colors.white),
                  ),
                  onTap: () {
                    // Cerrar el drawer y abrir el modal con el contexto del
                    // State (el del drawer muere con el pop y el modal, que
                    // carga su config con await, ya no abriría).
                    Navigator.pop(context);
                    showVipPromoDialog(this.context);
                  },
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showInitialVipPromoIfNeeded(BuildContext context) async {
    final role = ref.read(authStateProvider)?.role.toLowerCase() ?? 'user';
    if (role == 'uservip') return;

    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool('hide_vip_promo_modal') == true) return;
    final config = await VipPromoService.loadConfig();
    if (!context.mounted) return;

    var neverAgain = false;
    await showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => VipPromoDialog(
          config: config,
          showNeverAgain: true,
          neverAgainValue: neverAgain,
          onNeverAgainChanged: (v) => setDialogState(() => neverAgain = v),
          onLater: () {
            if (neverAgain) {
              prefs.setBool('hide_vip_promo_modal', true);
            }
            Navigator.pop(dialogContext);
          },
        ),
      ),
    );
    if (neverAgain) {
      await prefs.setBool('hide_vip_promo_modal', true);
    }
  }

  Widget _buildCarousel(List<Movie> popularMovies, BuildContext context) {
    return Column(
      children: [
        SizedBox(
          height: ResponsiveLayout.getCarouselHeight(context),
          child: PageView.builder(
            controller: _carouselController,
            onPageChanged: (index) =>
                setState(() => _currentCarouselPage = index),
            itemCount: popularMovies.length,
            itemBuilder: (context, index) {
              final movie = popularMovies[index];
              return _buildCarouselItem(movie);
            },
          ),
        ),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: List.generate(
            popularMovies.length,
            (index) => AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              margin: const EdgeInsets.symmetric(horizontal: 4),
              width: _currentCarouselPage == index ? 10 : 8,
              height: _currentCarouselPage == index ? 10 : 8,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _currentCarouselPage == index
                    ? const Color(0xFF00A3FF)
                    : Colors.white24,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCarouselItem(Movie movie) {
    return TvFocusWrapper(
      onTap: () {
        // Modo lite: el carrusel (tendencia) busca en el inteligente.
        if (AppConfig.liteMode) {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) => SmartSearchPage(initialQuery: movie.name),
            ),
          );
          return;
        }
        Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => MovieDetailsPage(movie: movie)),
        );
      },
      borderRadius: 25,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 5),
        child: EnergyFlowBorder(
          borderRadius: 25,
          borderWidth: 1.5,
          backgroundColor: Colors.transparent,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.network(
                  (movie.backdropUrl != null && movie.backdropUrl!.isNotEmpty)
                      ? movie.backdropUrl!
                      : movie.imagePath,
                  fit: BoxFit.cover,
                ),
                Container(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.transparent,
                        Colors.black.withOpacity(0.4),
                        Colors.black.withOpacity(0.9),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  bottom: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'EN TENDENCIA',
                          style: TextStyle(
                            color: Color(0xFF00E5FF),
                            fontWeight: FontWeight.bold,
                            letterSpacing: 1.2,
                            fontSize: 11,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          movie.name.toUpperCase(),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 26,
                            fontWeight: FontWeight.w900,
                            height: 1.1,
                          ),
                        ),
                        const SizedBox(height: 10),
                        if (movie.description != null)
                          Text(
                            movie.description!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: Colors.white.withOpacity(0.7),
                              fontSize: 13,
                            ),
                          ),
                        const SizedBox(height: 20),
                        Row(
                          children: [
                            Expanded(
                              child: Container(
                                height: 48,
                                decoration: BoxDecoration(
                                  gradient: const LinearGradient(
                                    colors: [
                                      Color(0xFF00A3FF),
                                      Color(0xFFD400FF),
                                    ],
                                  ),
                                  borderRadius: BorderRadius.circular(12),
                                  boxShadow: [
                                    BoxShadow(
                                      color: const Color(
                                        0xFF00A3FF,
                                      ).withOpacity(0.35),
                                      blurRadius: 15,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                child: ElevatedButton.icon(
                                  onPressed: () {
                                    // Modo lite: buscar en el inteligente.
                                    if (AppConfig.liteMode) {
                                      Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (_) => SmartSearchPage(
                                              initialQuery: movie.name),
                                        ),
                                      );
                                      return;
                                    }
                                    Navigator.push(
                                      context,
                                      MaterialPageRoute(
                                        builder: (_) =>
                                            MovieDetailsPage(movie: movie),
                                      ),
                                    );
                                  },
                                  icon: const Icon(Icons.play_arrow, size: 20),
                                  label: const Text(
                                    'Play Now',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      letterSpacing: 1.1,
                                    ),
                                  ),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: Colors.transparent,
                                    shadowColor: Colors.transparent,
                                    foregroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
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

  /// Abre un título inteligente directo en la pantalla de enlaces
  /// torrent/addon (solo estas secciones se saltan los detalles).
  Future<void> _openSmartItem(Map<String, dynamic> m) async {
    StorageService.saveSearchEntry(m);
    if (!mounted) return;
    // Modo lite: buscar el título en el buscador inteligente.
    if (AppConfig.liteMode) {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SmartSearchPage(
            initialQuery: m['name'] as String? ?? '',
          ),
        ),
      );
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => StreamListPage(
          movieName: m['name'] as String? ?? 'Película',
          poster: m['image'] as String? ?? '',
          year: m['year'] as String?,
          tmdbId: '${m['tmdbId']}',
          isSeries: false,
        ),
      ),
    );
  }

  /// Sección inteligente TMDB (top 20). Póster con borde tornasol animado;
  /// al tocar va directo a enlaces.
  Widget _buildSmartSection({
    required String title,
    required List<Map<String, dynamic>> items,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(
            left: 16,
            right: 16,
            top: 4,
            bottom: 8,
          ),
          child: Row(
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
          ),
        ),
        SizedBox(
          height: 210,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final m = items[index];
              final image = m['image'] as String? ?? '';
              final name = m['name'] as String? ?? '';
              // TvFocusWrapper: el póster es alcanzable con las flechas del
              // control remoto (un GestureDetector pelado lo saltaría).
              return TvFocusWrapper(
                onTap: () => _openSmartItem(m),
                borderRadius: 12,
                child: Container(
                  width: 120,
                  margin: const EdgeInsets.only(right: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      EnergyFlowBorder(
                        borderRadius: 12,
                        borderWidth: 1.2,
                        backgroundColor: const Color(0xFF1A1A1A),
                        child: SizedBox(
                          height: 150,
                          width: double.infinity,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(10),
                            child: image.isEmpty
                                ? const Center(
                                    child: Icon(
                                      Icons.movie_outlined,
                                      color: Colors.white24,
                                      size: 32,
                                    ),
                                  )
                                : Image.network(
                                    image,
                                    fit: BoxFit.cover,
                                    errorBuilder: (_, __, ___) =>
                                        const Center(
                                      child: Icon(
                                        Icons.broken_image_outlined,
                                        color: Colors.white24,
                                        size: 32,
                                      ),
                                    ),
                                  ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          height: 1.2,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 4),
      ],
    );
  }

  Widget _buildMovieSection(
    BuildContext context,
    String title,
    List<Movie> movies, {
    Category? category,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(
            left: 16,
            right: 16,
            top: 4,
            bottom: 8,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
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
              ),
              if (category != null)
                TextButton(
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            CategoryPage(category: category, movies: movies),
                      ),
                    );
                  },
                  child: const Text(
                    'VIEW ALL',
                    style: TextStyle(
                      color: Colors.white38,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
            ],
          ),
        ),
        SizedBox(
          height: ResponsiveLayout.getPosterHeight(context) + 60,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: movies.length,
            itemBuilder: (context, index) {
              final movie = movies[index];
              return _buildMovieCard(context, movie);
            },
          ),
        ),
        const SizedBox(height: 4),
      ],
    );
  }

  Widget _buildMovieCard(BuildContext context, Movie movie) {
    final double cardWidth = ResponsiveLayout.getPosterWidth(context);
    return Container(
      width: cardWidth,
      margin: const EdgeInsets.only(right: 8),
      child: TvFocusWrapper(
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => MovieDetailsPage(movie: movie)),
          );
        },
        borderRadius: 16,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                EnergyFlowBorder(
                  borderRadius: 16,
                  borderWidth: 1.2,
                  backgroundColor: Colors.white10,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(15),
                    child: SizedBox(
                      width: ResponsiveLayout.getPosterWidth(context),
                      height: ResponsiveLayout.getPosterHeight(context),
                      child: Image.network(
                        (ResponsiveLayout.isLandscape(context) &&
                                movie.backdropUrl != null &&
                                movie.backdropUrl!.isNotEmpty)
                            ? movie.backdropUrl!
                            : movie.imagePath,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => const Icon(
                          Icons.movie,
                          color: Colors.white24,
                          size: 50,
                        ),
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 8,
                  left: 8,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF00A3FF).withOpacity(0.8),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Text(
                      'MOVIE',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 8,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            MarqueeText(
              text: movie.name,
              style: TextStyle(
                fontSize: ResponsiveLayout.isLandscape(context) ? 14 : 18,
                fontWeight: FontWeight.bold,
                color: Colors.white,
              ),
              width: cardWidth,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHistorySection(
    BuildContext context,
    List<WatchHistory> history,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(
            left: 16,
            right: 16,
            top: 4,
            bottom: 8,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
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
                  const Text(
                    'CONTINUAR VIENDO',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 1.5,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
              TextButton(
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => const HistoryViewAllPage(),
                    ),
                  );
                },
                child: const Text(
                  'VIEW ALL',
                  style: TextStyle(
                    color: Colors.white38,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 260,
          child: ListView.builder(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: history.length,
            itemBuilder: (context, index) {
              return _buildHistoryCard(context, history[index]);
            },
          ),
        ),
        const SizedBox(height: 4),
      ],
    );
  }

  Widget _buildHistoryCard(BuildContext context, WatchHistory item) {
    final progress = item.lastPosition / item.totalDuration;

    return Container(
      width: 140,
      margin: const EdgeInsets.only(right: 8),
      child: TvFocusWrapper(
        onTap: () => _showHistoryOptionsModal(context, item),
        borderRadius: 16,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Stack(
              children: [
                EnergyFlowBorder(
                  borderRadius: 16,
                  borderWidth: 1.2,
                  backgroundColor: Colors.white10,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(15),
                    child: Stack(
                      children: [
                        SizedBox(
                          width: 140,
                          height: 200,
                          child: Image.network(
                            item.imagePath,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => const Icon(
                              Icons.movie,
                              color: Colors.white24,
                              size: 50,
                            ),
                          ),
                        ),
                        // Progress bar at the bottom of the card image
                        Positioned(
                          bottom: 0,
                          left: 0,
                          right: 0,
                          child: Column(
                            children: [
                              Container(
                                height: 4,
                                width: double.infinity,
                                color: Colors.white24,
                                alignment: Alignment.centerLeft,
                                child: FractionallySizedBox(
                                  widthFactor: progress.clamp(0.0, 1.0),
                                  child: Container(
                                    height: 4,
                                    decoration: const BoxDecoration(
                                      gradient: LinearGradient(
                                        colors: [
                                          Color(0xFF00A3FF),
                                          Color(0xFFD400FF),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        // Play icon overlay
                        Positioned.fill(
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: Colors.black.withOpacity(0.4),
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 30,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              item.title,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: Colors.white,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (item.subtitle != null)
              Text(
                item.subtitle!,
                style: const TextStyle(fontSize: 11, color: Colors.white54),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomNav() {
    return Consumer(
      builder: (context, ref, _) {
        final role = ref.watch(authStateProvider)?.role ?? 'user';
        final isVip = role.toLowerCase() == 'uservip';
        return Container(
          decoration: BoxDecoration(
            color: Colors.black.withOpacity(0.9),
            border: const Border(
              top: BorderSide(color: Colors.white10, width: 0.5),
            ),
          ),
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                _navItem(isVip, 0, Icons.movie_creation_outlined, 'PELÍCULAS'),
                _navItem(isVip, 1, Icons.live_tv_outlined, 'SERIES'),
                // Modo lite: sin TV en vivo → los índices se recorren.
                if (!AppConfig.liteMode)
                  _navItem(isVip, 2, Icons.tv_outlined, 'TV VIVO'),
                _navItem(isVip, AppConfig.liteMode ? 2 : 3,
                    Icons.download_rounded, 'DESCARGAS'),
                _navItem(isVip, AppConfig.liteMode ? 3 : 4,
                    Icons.person_outline, 'PERFIL'),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Item del nav inferior. Si es VIP, el seleccionado lleva gradiente
  /// tornasol animado y el resto azul visible; si no, blanco como siempre.
  Widget _navItem(bool isVip, int index, IconData icon, String label) {
    final selected = _currentTabIndex == index;
    final baseColor = selected
        ? Colors.white
        : (isVip ? const Color(0xFF00A3FF) : Colors.white38);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          icon,
          size: 24,
          color: baseColor,
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(
            fontSize: 10,
            color: baseColor,
          ),
        ),
      ],
    );
    final Widget inner = (isVip && selected)
        ? AnimatedBuilder(
            animation: _navController,
            builder: (_, child) {
              final c1 = HSVColor.fromAHSV(
                1,
                (_navController.value * 360) % 360,
                .9,
                1,
              ).toColor();
              final c2 = HSVColor.fromAHSV(
                1,
                ((_navController.value * 360) + 95) % 360,
                .8,
                1,
              ).toColor();
              return ShaderMask(
                shaderCallback: (bounds) =>
                    LinearGradient(colors: [c1, c2]).createShader(bounds),
                child: child,
              );
            },
            child: content,
          )
        : content;
    return Expanded(
      child: InkWell(
        onTap: () {
          _pageController.animateToPage(
            index,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeInOut,
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: inner,
        ),
      ),
    );
  }

  void _showHistoryOptionsModal(BuildContext context, WatchHistory item) {
    final canResume = item.lastPosition > 10000;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141414),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext ctx) {
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.8,
            ),
              child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    margin: const EdgeInsets.only(top: 10, bottom: 20),
                    height: 4,
                    width: 40,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  _buildHistoryOptionCard(
                    icon: Icons.play_circle_fill,
                    iconColor: const Color(0xFF00A3FF),
                    title: canResume ? 'Reanudar en la app' : 'Ver en la app',
                    subtitle: canResume
                        ? 'Continúa desde donde lo dejaste'
                        : null,
                    onTap: () {
                      Navigator.pop(ctx);
                      _launchMedia(context, item, resume: canResume);
                    },
                  ),
                  _buildHistoryOptionCard(
                    icon: Icons.cast,
                    iconColor: const Color(0xFF00A3FF),
                    title: 'Transmitir por Cast local',
                    subtitle: canResume
                        ? 'Retoma donde te quedaste en tu TV'
                        : 'Enviar a TV con Cast interno',
                    onTap: () {
                      Navigator.pop(ctx);
                      _launchHistoryCast(
                        context,
                        item,
                        mode: 'internal',
                        resume: canResume,
                      );
                    },
                  ),
                  _buildHistoryOptionCard(
                    icon: Icons.launch_rounded,
                    iconColor: const Color(0xFF00FF87),
                    title: 'Transmitir con Web Video Caster',
                    subtitle: canResume
                        ? 'Abre Web Video Caster y continua'
                        : 'Abrir en Web Video Caster',
                    onTap: () {
                      Navigator.pop(ctx);
                      _launchHistoryCast(
                        context,
                        item,
                        mode: 'wvc',
                        resume: canResume,
                      );
                    },
                  ),
                  _buildHistoryOptionCard(
                    icon: Icons.replay,
                    iconColor: Colors.white70,
                    title: 'Ver desde el principio',
                    onTap: () {
                      Navigator.pop(ctx);
                      _launchMedia(context, item, resume: false);
                    },
                  ),
                  _buildHistoryOptionCard(
                    icon: Icons.details,
                    iconColor: const Color(0xFFFFD54F),
                    title: 'Ver Detalle',
                    subtitle: 'Abrir pantalla inteligente (enlaces K7)',
                    onTap: () {
                      Navigator.pop(ctx);
                      _goToDetails(context, item);
                    },
                  ),
                  _buildHistoryOptionCard(
                    icon: Icons.info_outline,
                    iconColor: Colors.white70,
                    title: 'Selecionar Enlace',
                    onTap: () {
                      Navigator.pop(ctx);
                      _goToDetails(context, item);
                    },
                  ),
                  const SizedBox(height: 10),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildHistoryOptionCard({
    required IconData icon,
    required Color iconColor,
    required String title,
    String? subtitle,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: EnergyFlowBorder(
        borderRadius: 12,
        borderWidth: 1.2,
        duration: const Duration(seconds: 5),
        backgroundColor: const Color(0xFF1A1A1A),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              children: [
                Icon(icon, color: iconColor, size: 22),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          fontSize: 13,
                          color: Colors.white,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          subtitle!,
                          style: const TextStyle(
                            fontSize: 11,
                            color: Colors.white54,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showBatteryOptimizationDialog(BuildContext context) {
    if (!Platform.isAndroid) return;

    Future.delayed(const Duration(seconds: 2), () {
      if (!context.mounted) return;
      Permission.ignoreBatteryOptimizations.status.then((status) {
        if (status.isGranted || !context.mounted) return;
        showDialog(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            backgroundColor: const Color(0xFF121214),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(24),
              side: BorderSide(
                color: Colors.white.withOpacity(0.1),
                width: 0.5,
              ),
            ),
            title: Column(
              children: [
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.amber.withOpacity(0.1),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.battery_saver_rounded,
                    color: Colors.amber,
                    size: 32,
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  'Optimización de Batería',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 0.5,
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Para garantizar que las descargas y la transmisión a tu TV no se interrumpan, K7-MOVIE necesita ejecutarse sin restricciones de energía.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.7),
                    fontSize: 14,
                    height: 1.5,
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white.withOpacity(0.05),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.info_outline,
                        color: Color(0xFF00A3FF),
                        size: 18,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Selecciona "Sin restricciones" en el siguiente menú.',
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.5),
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            actionsAlignment: MainAxisAlignment.spaceEvenly,
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(
                  'MÁS TARDE',
                  style: TextStyle(
                    color: Colors.white.withOpacity(0.4),
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              ElevatedButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  Permission.ignoreBatteryOptimizations.request();
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF00A3FF),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  elevation: 8,
                  shadowColor: const Color(0xFF00A3FF).withOpacity(0.5),
                ),
                child: const Text(
                  'CONFIGURAR',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
            ],
          ),
        );
      });
    });
  }

  /// Abre SIEMPRE la pantalla de detalle INTELIGENTE (`StreamListPage`), que
  /// además de Torrentio/Latam ya está conectada con el catálogo K7MOVIE.
  /// El "Ver Detalle" de Continuar Viendo ya no abre el detalle original
  /// porque ahí no aparecen los enlaces inteligentes.
  Future<void> _goToDetails(BuildContext context, WatchHistory item) async {
    final tmdbId = await _resolveHistoryTmdbId(item);
    if (!context.mounted) return;
    if (tmdbId == null || tmdbId.isEmpty) {
      // Sin id de TMDB no existe página inteligente posible (la página
      // inteligente necesita tmdbId): se conserva el detalle original.
      _goToLegacyDetails(context, item);
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => StreamListPage(
          movieName: item.title,
          poster: item.imagePath,
          tmdbId: tmdbId,
          isSeries: item.mediaType == 'series',
        ),
      ),
    );
  }

  /// Resuelve el id numérico de TMDB de un item de Continuar Viendo.
  /// Los items del buscador inteligente (y los de torrent/HTTP directo) ya
  /// guardan el id de TMDB en `mediaId`; los del catálogo K7 guardan un UUID,
  /// así que se busca la película/serie y se usa su campo `tmdbId`.
  Future<String?> _resolveHistoryTmdbId(WatchHistory item) async {
    final mediaId = item.mediaId.trim();
    if (mediaId.isEmpty) return null;
    if (int.tryParse(mediaId) != null) return mediaId;

    if (item.mediaType == 'series') {
      for (final s in ref.read(seriesListProvider).value ?? <Series>[]) {
        if (s.id == mediaId) {
          final id = s.tmdbId?.trim();
          if (id != null && id.isNotEmpty) return id;
        }
      }
      try {
        final series =
            await ref.read(seriesRepositoryProvider).getSeriesById(mediaId);
        final id = series?.tmdbId?.trim();
        if (id != null && id.isNotEmpty) return id;
      } catch (e) {
        print('⚠️ [HISTORY] tmdbId no resuelto para la serie $mediaId: $e');
      }
      return null;
    }

    for (final m in ref.read(moviesProvider).value ?? <Movie>[]) {
      if (m.id == mediaId) {
        final id = m.tmdbId?.trim();
        if (id != null && id.isNotEmpty) return id;
      }
    }
    try {
      final movies = await ref.read(movieRepositoryProvider).getMovies();
      for (final m in movies) {
        if (m.id == mediaId) {
          final id = m.tmdbId?.trim();
          if (id != null && id.isNotEmpty) return id;
        }
      }
    } catch (e) {
      print('⚠️ [HISTORY] tmdbId no resuelto para la película $mediaId: $e');
    }
    return null;
  }

  /// Detalle original del catálogo (solo como último recurso cuando el item
  /// de historial no tiene tmdbId asociado).
  void _goToLegacyDetails(BuildContext context, WatchHistory item) {
    if (item.mediaType == 'movie') {
      final movie = (ref.read(moviesProvider).value ?? []).firstWhere(
        (m) => m.id == item.mediaId,
        orElse: () => Movie(
          id: item.mediaId,
          name: item.title,
          imagePath: item.imagePath,
          categoryId: '',
          description: '',
          rating: 0,
          year: '',
          createdAt: DateTime.now(),
          isPopular: false,
        ),
      );
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => MovieDetailsPage(movie: movie)),
      );
    } else {
      final series = (ref.read(seriesListProvider).value ?? []).firstWhere(
        (s) => s.id == item.mediaId,
        orElse: () => Series(
          id: item.mediaId,
          name: item.title,
          imagePath: item.imagePath,
          categoryId: '',
          description: '',
          rating: 0,
          year: '',
          createdAt: DateTime.now(),
          isPopular: false,
        ),
      );
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SeriesDetailsPage(
            series: series,
            centerOnEpisodeId: item.episodeId,
          ),
        ),
      );
    }
  }

  /// Método factorizado para iniciar el contenido.
  Future<void> _launchMedia(
    BuildContext context,
    WatchHistory item, {
    required bool resume,
  }) async {
    if (_isDirectHttpHistoryItem(item)) {
      if (item.mediaType == 'movie') {
        await _playDirectHttpMovieFromHistory(context, item, resume: resume);
      } else {
        await _playDirectHttpSeriesFromHistory(context, item, resume: resume);
      }
      return;
    }
    // Historial viejo de algo 5 sin directUrl: no usar primer enlace,
    // mejor ir a detalle para que el usuario elija el capítulo/enlace correcto.
    // El directUrl se guardará correctamente la próxima vez que reproduzca.
    if (!_isDirectHttpHistoryItem(item) &&
        !_isTorrentHistoryItem(item) &&
        (item.videoOptionId?.startsWith('tt') ?? false)) {
      _goToDetails(context, item);
      return;
    }
    if (_isTorrentHistoryItem(item)) {
      if (item.mediaType == 'movie') {
        await _playTorrentMovieFromHistory(context, item, resume: resume);
      } else {
        // Serie por torrent: se reproduce el capítulo EXACTO del torrent
        // guardado en el historial (infoHash + fileIdx), reusando la descarga
        // completa si ya está en disco, o limpiando caché y descargando el
        // enlace torrent de ese capítulo si no. Ya no se manda a la pantalla
        // de enlaces para elegir de nuevo.
        await _playTorrentSeriesFromHistory(context, item, resume: resume);
      }
      return;
    }

    final startPos = resume
        ? Duration(milliseconds: item.lastPosition)
        : Duration.zero;

    if (item.mediaType == 'movie') {
      List<VideoOption> allOptions = [];
      try {
        allOptions = await ref
            .read(movieRepositoryProvider)
            .getVideoOptions(item.mediaId);
      } catch (e) {
        print('⚠️ [HISTORY] getVideoOptions fallo para mediaId=${item.mediaId}: $e -> _goToDetails');
        if (!context.mounted) return;
        _goToDetails(context, item);
        return;
      }
      if (allOptions.isEmpty) {
        if (!context.mounted) return;
        _goToDetails(context, item);
        return;
      }

      // Fetch the movie to get creditsStartTime
      final movie = (ref.read(moviesProvider).value ?? []).firstWhere(
        (m) => m.id == item.mediaId,
        orElse: () => Movie(
          id: item.mediaId,
          name: item.title,
          imagePath: item.imagePath,
          categoryId: '',
          description: '',
          rating: 0,
          year: '',
          createdAt: DateTime.now(),
          isPopular: false,
        ),
      );

      // Preferir el enlace que el usuario eligió la última vez
      final option = item.videoOptionId != null
          ? allOptions.firstWhere(
              (o) => o.id == item.videoOptionId,
              orElse: () => allOptions.first,
            )
          : allOptions.first;

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => MovieDetailsPage(
            movie: movie,
            autoPlayVideoOptionId: option.id,
            autoPlayStartPosition: startPos,
          ),
        ),
      );
    } else {
      // Series: ir a detalles con parámetros de auto-play
      if (!context.mounted) return;

      // Intentamos obtener los detalles completos de la serie desde el repositorio si no está en la lista cacheada.
      Series? series;
      final cachedList = ref.read(seriesListProvider).value ?? [];
      try {
        series = cachedList.firstWhere((s) => s.id == item.mediaId);
      } catch (_) {
        series = await ref
            .read(seriesRepositoryProvider)
            .getSeriesById(item.mediaId);
      }

      series ??= Series(
        id: item.mediaId,
        name: item.title,
        imagePath: item.imagePath,
        categoryId: '',
        description: '',
        rating: 0,
        year: '',
        createdAt: DateTime.now(),
        isPopular: false,
      );

      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => SeriesDetailsPage(
            series: series!,
            autoPlayEpisodeId: item.episodeId,
            autoPlayVideoOptionId: item.videoOptionId,
            autoPlayStartPosition: startPos,
          ),
        ),
      );
    }
  }

  /// Detecta si un item de "Continuar Viendo" proviene de un torrent (los
  /// torrents se registran en el historial con `videoOptionId` = imdb id).
  bool _isTorrentHistoryItem(WatchHistory item) =>
      (item.videoOptionId?.startsWith('tt') ?? false) &&
      item.mediaId.isNotEmpty &&
      (item.torrentInfoHash != null && item.torrentInfoHash!.isNotEmpty);

  /// Detecta si un item de "Continuar Viendo" proviene de Addon Latam /
  /// algoritmo 5 (http directo). Se guarda `directUrl` en el historial.
  bool _isDirectHttpHistoryItem(WatchHistory item) =>
      item.directUrl != null && item.directUrl!.isNotEmpty;

  /// Devuelve el stream desde el torrent EXACTO que se reproduce/aprueba en el
  /// historial (infoHash + fileIdx guardados al jugar), saltándose la
  /// re-resolución por addons. `_resolveBestMovieStream` puede devolver un
  /// infohash distinto entre sesiones (p.ej. uno sin seeders que jamás obtiene
  /// metadata), por eso reanudar debe usar SIEMPRE el torrent persistido.
  TorrentStream? _historyTorrentStream(WatchHistory item) {
    final infoHash = item.torrentInfoHash;
    if (infoHash == null || infoHash.isEmpty) return null;
    return TorrentStream(
      name: item.title,
      title: item.title,
      infoHash: infoHash,
      fileIdx: item.torrentFileIdx,
      quality: 'Auto',
    );
  }

  /// Re-resuelve el mejor stream http directo (Addon Latam / algo 5) para el imdbId.
  Future<TorrentStream?> _resolveBestDirectHttpStream(String imdbId) async {
    final controller = ref.read(addonsProvider.notifier);
    await controller.load();
    final addons = ref.read(addonsProvider).valueOrNull ?? [];
    for (final addon in addons) {
      try {
        final streams = await ref
            .read(addonRepositoryProvider)
            .getStreams(addon: addon, imdbId: imdbId, type: 'movie');
        for (final s in streams) {
          if (s.url != null && s.url!.isNotEmpty) return s;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Re-resuelve el mejor stream de torrent (mayor seeders) para el imdbId.
  Future<TorrentStream?> _resolveBestMovieStream(String imdbId) async {
    final controller = ref.read(addonsProvider.notifier);
    await controller.load();
    final addons = ref.read(addonsProvider).valueOrNull ?? [];
    TorrentStream? best;
    for (final addon in addons) {
      try {
        final streams = await ref
            .read(addonRepositoryProvider)
            .getStreams(addon: addon, imdbId: imdbId, type: 'movie');
        for (final s in streams) {
          if (s.infoHash == null || s.infoHash!.isEmpty) continue;
          if (best == null || (s.seeders ?? 0) > (best.seeders ?? 0)) best = s;
        }
      } catch (_) {}
    }
    return best;
  }

  /// Descarga el torrent de la película con el diálogo de % visible y
  /// posteriormente arranca el reproductor (reanudar o desde el principio).
  Future<void> _playTorrentMovieFromHistory(
    BuildContext context,
    WatchHistory item, {
    required bool resume,
  }) async {
    final imdbId = item.videoOptionId;
    if (imdbId == null) {
      _goToDetails(context, item);
      return;
    }
    // Guard anti doble-arranque: si ya hay un startStreaming en curso para este
    // mediaId (p.ej. el usuario tocó 2 veces "Reanudar" mientras el 1º seguía
    // resolviendo metadata), ignoramos el 2º tap. Re-arrancar el mismo torrent
    // aborta el 1º (dispose) y provoca "Unhandled Exception: Torrent
    // desaparecido" en su _waitForMetadata.
    final launchKey = item.mediaId;
    if (_pendingTorrentInit.contains(launchKey)) {
      print('TORRENT_DBG: ignoro tap repetido de torrent para mediaId=$launchKey');
      return;
    }
    _pendingTorrentInit.add(launchKey);

    final stream = _historyTorrentStream(item) ??
        await _resolveBestMovieStream(imdbId);
    if (!context.mounted) return;
    if (stream == null || stream.infoHash == null) {
      _pendingTorrentInit.remove(launchKey);
      _goToDetails(context, item);
      return;
    }

    // Anuncio recompensado ANTES de empezar la descarga del torrent.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: item.mediaId,
      mediaType: item.mediaType,
    );
    if (!adOk || !context.mounted) {
      _pendingTorrentInit.remove(launchKey);
      return;
    }

    final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
    );

    TorrentStreamingHandle? handle;
    try {
      final h = await TorrentStreamingService.instance.startStreaming(
        infoHash: stream.infoHash!,
        fileIndex: stream.fileIdx,
        knownSizeBytes: stream.sizeBytes,
        progressToReport: progressNotifier,
        resumeFromCache: true,
      );
      handle = h;
      h.progress.addListener(
        () => progressNotifier.value = h.progress.value,
      );
    } catch (e) {
      _pendingTorrentInit.remove(launchKey);
      if (!context.mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo reproducir el torrent: $e')),
      );
      return;
    }
    _pendingTorrentInit.remove(launchKey);
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();

    final startPos = resume
        ? Duration(milliseconds: item.lastPosition)
        : Duration.zero;
    final option = VideoOption(
      id: imdbId,
      movieId: item.mediaId,
      serverImagePath: item.imagePath,
      resolution: stream.quality ?? 'Auto',
      videoUrl: handle.session.localPath,
      language: stream.language,
      extractionAlgorithm: 4,
    );
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName: item.title,
          videoOptions: [option],
          mediaId: item.mediaId,
          mediaType: 'movie',
          imagePath: item.imagePath,
          extractionAlgorithm: 4,
          startPosition: startPos,
          torrentDownloadProgress: handle,
          skipAd: true,
          externalSubtitles: [
            for (final s in stream.subtitles)
              SubtitleInfo(language: s.language, url: s.url),
          ],
        ),
      ),
    ).then((_) {
      // Libera el torrent y detiene la descarga en 2º plano al cerrar el player.
      if (handle != null) {
        TorrentStreamingService.instance.stop(handle!.session);
      }
    });
  }

  /// Reproduce el capítulo de una serie TORRENT directamente desde "Continuar
  /// Viendo": usa SIEMPRE el torrent EXACTO guardado en el historial
  /// (infoHash + fileIdx del enlace de ese capítulo), en lugar de mandar al
  /// usuario a la pantalla de capítulos/enlaces. Si ese torrent ya está
  /// descargado al 100% en disco lo reproduce de inmediato; si no, limpia la
  /// caché de otros infohashes y descarga el enlace torrent del capítulo.
  Future<void> _playTorrentSeriesFromHistory(
    BuildContext context,
    WatchHistory item, {
    required bool resume,
  }) async {
    final imdbId = item.videoOptionId;
    if (imdbId == null) {
      _goToDetails(context, item);
      return;
    }
    final launchKey = item.mediaId;
    if (_pendingTorrentInit.contains(launchKey)) {
      print('TORRENT_DBG: ignoro tap repetido de serie para mediaId=$launchKey');
      return;
    }
    _pendingTorrentInit.add(launchKey);

    final stream = _historyTorrentStream(item);
    if (!context.mounted) return;
    if (stream == null || stream.infoHash == null) {
      _pendingTorrentInit.remove(launchKey);
      _goToDetails(context, item);
      return;
    }

    // Anuncio recompensado ANTES de empezar la descarga del torrent.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: item.mediaId,
      mediaType: item.mediaType,
    );
    if (!adOk || !context.mounted) {
      _pendingTorrentInit.remove(launchKey);
      return;
    }

    final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
    );

    TorrentStreamingHandle? handle;
    try {
      final h = await TorrentStreamingService.instance.startStreaming(
        infoHash: stream.infoHash!,
        fileIndex: stream.fileIdx,
        knownSizeBytes: stream.sizeBytes,
        progressToReport: progressNotifier,
        resumeFromCache: true,
      );
      handle = h;
      h.progress.addListener(
        () => progressNotifier.value = h.progress.value,
      );
    } catch (e) {
      _pendingTorrentInit.remove(launchKey);
      if (!context.mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo reproducir el capítulo: $e')),
      );
      return;
    }
    _pendingTorrentInit.remove(launchKey);
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();

    final startPos = resume
        ? Duration(milliseconds: item.lastPosition)
        : Duration.zero;
    // Título con el capítulo: en el historial los torrents guardan la serie en
    // `title` y el capítulo en `subtitle` (p.ej. "S1 E5: Capítulo").
    final chapterLabel = (item.subtitle != null && item.subtitle!.isNotEmpty)
        ? '${item.title} · ${item.subtitle}'
        : item.title;
    final option = VideoOption(
      id: imdbId,
      movieId: item.mediaId,
      serverImagePath: item.imagePath,
      resolution: stream.quality ?? 'Auto',
      videoUrl: handle.session.localPath,
      language: stream.language,
      extractionAlgorithm: 4,
    );
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName: chapterLabel,
          videoOptions: [option],
          mediaId: item.mediaId,
          episodeId: item.episodeId,
          mediaType: 'series',
          imagePath: item.imagePath,
          subtitleLabel: item.subtitle,
          extractionAlgorithm: 4,
          startPosition: startPos,
          torrentDownloadProgress: handle,
          skipAd: true,
          externalSubtitles: [
            for (final s in stream.subtitles)
              SubtitleInfo(language: s.language, url: s.url),
          ],
        ),
      ),
    ).then((_) {
      // Libera el torrent y detiene la descarga en 2º plano al cerrar el player.
      if (handle != null) {
        TorrentStreamingService.instance.stop(handle!.session);
      }
    });
  }

  /// Reproduce una peli Addon Latam (algo 5 / http directo) desde "Continuar
  /// viendo" usando la URL guardada en `directUrl`. Es reproducción directa
  /// con VideoPlayerPage algoritmo 5 y resume si corresponde.
  Future<void> _playDirectHttpMovieFromHistory(
    BuildContext context,
    WatchHistory item, {
    required bool resume,
  }) async {
    final url = item.directUrl;
    if (url == null || url.isEmpty) {
      _goToDetails(context, item);
      return;
    }
    // Anuncio recompensado ANTES de reproducir desde "Continuar viendo" para
    // streams http directos (Addon Latam / otros), igual que con torrents.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: item.mediaId,
      mediaType: item.mediaType,
    );
    if (!adOk || !context.mounted) return;
    final startPos = resume ? Duration(milliseconds: item.lastPosition) : Duration.zero;
    final option = VideoOption(
      id: item.videoOptionId ?? item.mediaId,
      movieId: item.mediaId,
      serverImagePath: item.imagePath,
      resolution: 'Auto',
      videoUrl: url,
      extractionAlgorithm: 5,
    );
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName: item.title,
          videoOptions: [option],
          mediaId: item.mediaId,
          mediaType: 'movie',
          imagePath: item.imagePath,
          extractionAlgorithm: 5,
          startPosition: startPos,
          skipAd: true,
        ),
      ),
    );
  }

  Future<void> _playDirectHttpSeriesFromHistory(
    BuildContext context,
    WatchHistory item, {
    required bool resume,
  }) async {
    final url = item.directUrl;
    if (url == null || url.isEmpty) {
      _goToDetails(context, item);
      return;
    }
    // Anuncio recompensado ANTES de reproducir desde "Continuar viendo" para
    // streams http directos (Addon Latam / otros), igual que con torrents.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: item.mediaId,
      mediaType: item.mediaType,
    );
    if (!adOk || !context.mounted) return;
    final startPos = resume ? Duration(milliseconds: item.lastPosition) : Duration.zero;
    final chapterLabel = (item.subtitle != null && item.subtitle!.isNotEmpty)
        ? '${item.title} · ${item.subtitle}'
        : item.title;
    final option = VideoOption(
      id: item.videoOptionId ?? item.mediaId,
      movieId: item.mediaId,
      serverImagePath: item.imagePath,
      resolution: 'Auto',
      videoUrl: url,
      extractionAlgorithm: 5,
    );
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VideoPlayerPage(
          movieName: chapterLabel,
          videoOptions: [option],
          mediaId: item.mediaId,
          mediaType: 'series',
          imagePath: item.imagePath,
          episodeId: item.episodeId,
          extractionAlgorithm: 5,
          startPosition: startPos,
          skipAd: true,
        ),
      ),
    );
  }

  /// Sirve un archivo local de torrent vía HTTP localhost para que WVC (app
  /// externa) pueda leerlo. Igual a lo que hace stream_list_page._launchWvcCast.
  /// Devuelve una URL http://127.0.0.1:port/local/<fileId>.ext.
  Future<String> _serveFileForWvc(String localPath) async {
    final rawPath = localPath.replaceFirst('file://', '');
    await MediaProxyService().start();
    final fileId = rawPath.hashCode.abs().toString();
    MediaProxyService().registerLocalFile(fileId, rawPath);
    final ext = rawPath.contains('.') ? rawPath.split('.').last : 'mkv';
    return 'http://127.0.0.1:${MediaProxyService().port}/local/$fileId.$ext';
  }

  /// Descarga el torrent de la película con % visible y después transmite por
  /// el modo indicado (cast local o Web Video Caster), usando el archivo local.
  Future<void> _castTorrentMovieFromHistory(
    BuildContext context,
    WatchHistory item, {
    required String mode,
    required bool resume,
  }) async {
    final imdbId = item.videoOptionId;
    if (imdbId == null) {
      _goToDetails(context, item);
      return;
    }
    final launchKey = item.mediaId;
    if (_pendingTorrentInit.contains(launchKey)) {
      print('TORRENT_DBG: ignoro tap repetido de cast para mediaId=$launchKey');
      return;
    }
    _pendingTorrentInit.add(launchKey);

    final stream = _historyTorrentStream(item) ??
        await _resolveBestMovieStream(imdbId);
    if (!context.mounted) return;
    if (stream == null || stream.infoHash == null) {
      _pendingTorrentInit.remove(launchKey);
      _goToDetails(context, item);
      return;
    }

    // Anuncio recompensado ANTES de empezar la descarga del torrent.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: item.mediaId,
      mediaType: item.mediaType,
    );
    if (!adOk || !context.mounted) {
      _pendingTorrentInit.remove(launchKey);
      return;
    }

    final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
    );

    TorrentStreamingHandle? handle;
    try {
      final h = await TorrentStreamingService.instance.startStreaming(
        infoHash: stream.infoHash!,
        fileIndex: stream.fileIdx,
        knownSizeBytes: stream.sizeBytes,
        progressToReport: progressNotifier,
        resumeFromCache: true,
      );
      handle = h;
      h.progress.addListener(
        () => progressNotifier.value = h.progress.value,
      );
    } catch (e) {
      _pendingTorrentInit.remove(launchKey);
      if (!context.mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo transmitir el torrent: $e')),
      );
      return;
    }
    _pendingTorrentInit.remove(launchKey);
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();

    final startPos = resume
        ? Duration(milliseconds: item.lastPosition)
        : Duration.zero;
final totalDuration = item.totalDuration > 0
        ? Duration(milliseconds: item.totalDuration)
        : null;

    final localPath = handle.session.localPath;
    // Para WVC: servir el archivo por HTTP localhost (app externa no puede leer
    // rutas file:// privadas de la sandbox, y depende de la extensión).
    final videoUrl = mode == 'wvc'
        ? await _serveFileForWvc(localPath)
        : localPath;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141414),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => CastButton(
        videoUrl: videoUrl,
        localFilePath: localPath,
        title: item.title,
        imageUrl: item.imagePath,
        currentPosition: startPos,
        duration: totalDuration,
        mediaId: item.mediaId,
        mediaType: item.mediaType,
        subtitleLabel: item.subtitle,
        videoOptionId: item.videoOptionId,
        showImmediately: true,
        preferredLaunchMode: mode,
        skipAd: true,
      ),
    );
  }

  /// Descarga/recupera el capítulo de una serie TORRENT y lo transmite por el
  /// modo indicado (cast local o Web Video Caster) desde el torrent EXACTO del
  /// historial (infoHash + fileIdx), igual que las películas.
  Future<void> _castTorrentSeriesFromHistory(
    BuildContext context,
    WatchHistory item, {
    required String mode,
    required bool resume,
  }) async {
    if (item.videoOptionId == null || !_isTorrentHistoryItem(item)) {
      _goToDetails(context, item);
      return;
    }
    final launchKey = item.mediaId;
    if (_pendingTorrentInit.contains(launchKey)) {
      print('TORRENT_DBG: ignoro tap repetido de cast serie para mediaId=$launchKey');
      return;
    }
    _pendingTorrentInit.add(launchKey);

    final stream = _historyTorrentStream(item);
    if (!context.mounted) return;
    if (stream == null || stream.infoHash == null) {
      _pendingTorrentInit.remove(launchKey);
      _goToDetails(context, item);
      return;
    }

    // Anuncio recompensado ANTES de empezar la descarga del torrent.
    final adOk = await requireRewardedAdForTorrent(
      context,
      ref,
      mediaId: item.mediaId,
      mediaType: item.mediaType,
    );
    if (!adOk || !context.mounted) {
      _pendingTorrentInit.remove(launchKey);
      return;
    }

    final progressNotifier = ValueNotifier<TorrentDownloadProgress?>(null);
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => TorrentLoadingDialog(progress: progressNotifier),
    );

    TorrentStreamingHandle? handle;
    try {
      final h = await TorrentStreamingService.instance.startStreaming(
        infoHash: stream.infoHash!,
        fileIndex: stream.fileIdx,
        knownSizeBytes: stream.sizeBytes,
        progressToReport: progressNotifier,
        resumeFromCache: true,
      );
      handle = h;
      h.progress.addListener(
        () => progressNotifier.value = h.progress.value,
      );
    } catch (e) {
      _pendingTorrentInit.remove(launchKey);
      if (!context.mounted) return;
      Navigator.of(context, rootNavigator: true).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('No se pudo transmitir el torrent: $e')),
      );
      return;
    }
    _pendingTorrentInit.remove(launchKey);
    if (!context.mounted) return;
    Navigator.of(context, rootNavigator: true).pop();

    final startPos = resume
        ? Duration(milliseconds: item.lastPosition)
        : Duration.zero;
    final totalDuration = item.totalDuration > 0
        ? Duration(milliseconds: item.totalDuration)
        : null;

    final localPath = handle.session.localPath;
    // Para WVC: servir el archivo por HTTP localhost (app externa no puede leer
    // rutas file:// privadas de la sandbox).
    final videoUrl = mode == 'wvc'
        ? await _serveFileForWvc(localPath)
        : localPath;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141414),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => CastButton(
        videoUrl: videoUrl,
        localFilePath: localPath,
        title: (item.subtitle != null && item.subtitle!.isNotEmpty)
            ? '${item.title} · ${item.subtitle}'
            : item.title,
        imageUrl: item.imagePath,
        currentPosition: startPos,
        duration: totalDuration,
        mediaId: item.mediaId,
        episodeId: item.episodeId,
        mediaType: 'series',
        subtitleLabel: item.subtitle,
        videoOptionId: item.videoOptionId,
        showImmediately: true,
        preferredLaunchMode: mode,
        skipAd: true,
      ),
    );
  }

  Future<void> _launchHistoryCast(
    BuildContext context,
    WatchHistory item, {
    required String mode,
    required bool resume,
  }) async {
    if (_isDirectHttpHistoryItem(item)) {
      // Anuncio recompensado ANTES de transmitir desde "Continuar viendo" para
      // streams http directos (Addon Latam / otros), igual que con torrents.
      final adOk = await requireRewardedAdForTorrent(
        context,
        ref,
        mediaId: item.mediaId,
        mediaType: item.mediaType,
      );
      if (!adOk || !context.mounted) return;
      final startPos = resume ? Duration(milliseconds: item.lastPosition) : Duration.zero;
      final totalDuration = item.totalDuration > 0 ? Duration(milliseconds: item.totalDuration) : null;
      // Direct http (Addon Latam / algo 5): CastButton con URL directa.
      showModalBottomSheet(
        context: context,
        backgroundColor: const Color(0xFF141414),
        isScrollControlled: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        builder: (_) => CastButton(
          videoUrl: item.directUrl!,
          title: item.title,
          imageUrl: item.imagePath,
          currentPosition: startPos,
          duration: totalDuration,
          mediaId: item.mediaId,
          mediaType: item.mediaType,
          subtitleLabel: item.subtitle,
          videoOptionId: item.videoOptionId,
          showImmediately: true,
          preferredLaunchMode: mode,
          skipAd: true,
        ),
      );
      return;
    }
    if (_isTorrentHistoryItem(item)) {
      if (item.mediaType == 'movie') {
        await _castTorrentMovieFromHistory(context, item, mode: mode, resume: resume);
      } else {
        await _castTorrentSeriesFromHistory(context, item, mode: mode, resume: resume);
      }
      return;
    }

    final castData = await _resolveHistoryCastData(item, resume: resume);
    if (!context.mounted || castData == null) {
      if (context.mounted) {
        _goToDetails(context, item);
      }
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF141414),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => CastButton(
        videoUrl: castData.videoUrl,
        title: castData.title,
        imageUrl: castData.imageUrl,
        headers: castData.headers,
        algorithm: castData.algorithm,
        currentPosition: castData.startPosition,
        duration: castData.duration,
        mediaId: castData.mediaId,
        episodeId: castData.episodeId,
        mediaType: castData.mediaType,
        subtitleLabel: castData.subtitleLabel,
        videoOptionId: castData.videoOptionId,
        showImmediately: true,
        preferredLaunchMode: mode,
      ),
    );
  }

  Future<_HistoryCastData?> _resolveHistoryCastData(
    WatchHistory item, {
    required bool resume,
  }) async {
    final startPos = resume
        ? Duration(milliseconds: item.lastPosition)
        : Duration.zero;
    final totalDuration = item.totalDuration > 0
        ? Duration(milliseconds: item.totalDuration)
        : null;

    if (item.mediaType == 'movie') {
      final allOptions = await ref
          .read(movieRepositoryProvider)
          .getVideoOptions(item.mediaId);
      if (allOptions.isEmpty) return null;

      final option = item.videoOptionId != null
          ? allOptions.firstWhere(
              (o) => o.id == item.videoOptionId,
              orElse: () => allOptions.first,
            )
          : allOptions.first;

      return _HistoryCastData(
        videoUrl: option.videoUrl,
        headers: {
          'Referer': option.videoUrl,
          'User-Agent':
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36',
        },
        algorithm: option.extractionAlgorithm,
        title: item.title,
        imageUrl: item.imagePath,
        mediaId: item.mediaId,
        mediaType: item.mediaType,
        videoOptionId: option.id,
        startPosition: startPos,
        duration: totalDuration,
      );
    }

    final cachedList = ref.read(seriesListProvider).value ?? [];
    Series? series;
    try {
      series = cachedList.firstWhere((s) => s.id == item.mediaId);
    } catch (_) {
      series = await ref
          .read(seriesRepositoryProvider)
          .getSeriesById(item.mediaId);
    }
    if (series == null || item.episodeId == null) return null;

    final seasons = await ref
        .read(seriesRepositoryProvider)
        .getSeasonsForSeries(series.id);

    Episode? targetEpisode;
    for (final season in seasons) {
      final episodes = await ref
          .read(seriesRepositoryProvider)
          .getEpisodesForSeason(season.id);
      try {
        targetEpisode = episodes.firstWhere((e) => e.id == item.episodeId);
        break;
      } catch (_) {}
    }

    if (targetEpisode == null) return null;

    final eUrl = item.videoOptionId != null
        ? targetEpisode.urls.firstWhere(
            (u) => u.optionId == item.videoOptionId,
            orElse: () => targetEpisode!.urls.isNotEmpty
                ? targetEpisode.urls.first
                : EpisodeUrl(
                    url: targetEpisode.url,
                    optionId: item.videoOptionId,
                    extractionAlgorithm: targetEpisode.extractionAlgorithm,
                  ),
          )
        : (targetEpisode.urls.isNotEmpty
              ? targetEpisode.urls.first
              : EpisodeUrl(
                  url: targetEpisode.url,
                  extractionAlgorithm: targetEpisode.extractionAlgorithm,
                ));

    return _HistoryCastData(
      videoUrl: eUrl.url,
      headers: {
        'Referer': eUrl.url,
        'User-Agent':
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/123.0.0.0 Safari/537.36',
      },
      algorithm: eUrl.extractionAlgorithm,
      title: item.title,
      imageUrl: item.imagePath,
      mediaId: item.mediaId,
      episodeId: item.episodeId,
      mediaType: item.mediaType,
      subtitleLabel: item.subtitle,
      videoOptionId: eUrl.optionId ?? item.videoOptionId,
      startPosition: startPos,
      duration: totalDuration,
    );
  }
}

class _HistoryCastData {
  final String videoUrl;
  final Map<String, String>? headers;
  final int algorithm;
  final String title;
  final String? imageUrl;
  final String mediaId;
  final String? episodeId;
  final String mediaType;
  final String? subtitleLabel;
  final String? videoOptionId;
  final Duration startPosition;
  final Duration? duration;

  const _HistoryCastData({
    required this.videoUrl,
    required this.headers,
    required this.algorithm,
    required this.title,
    required this.imageUrl,
    required this.mediaId,
    this.episodeId,
    required this.mediaType,
    this.subtitleLabel,
    this.videoOptionId,
    required this.startPosition,
    required this.duration,
  });
}

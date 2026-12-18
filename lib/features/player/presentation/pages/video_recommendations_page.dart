import 'package:flutter/material.dart';

import '../../../../core/services/tmdb_service.dart';
import '../../../../shared/widgets/energy_flow_border.dart';
import '../../../addons/presentation/pages/stream_list_page.dart';

/// Página que aparece al TERMINAR un capítulo o película: muestra 10
/// recomendaciones de TMDB para el título visto (posters) y un botón para
/// volver al inicio. El botón atrás de Android TAMBIÉN lleva al inicio.
class VideoRecommendationsPage extends StatefulWidget {
  const VideoRecommendationsPage({
    super.key,
    required this.titleName,
    required this.tmdbId,
    required this.isSeries,
    this.posterUrl,
  });

  final String titleName;
  final String tmdbId;
  final bool isSeries;
  final String? posterUrl;

  @override
  State<VideoRecommendationsPage> createState() =>
      _VideoRecommendationsPageState();
}

class _VideoRecommendationsPageState extends State<VideoRecommendationsPage> {
  List<Map<String, dynamic>> _recommendations = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (widget.tmdbId.isEmpty) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    try {
      final recs = await TmdbService.getRecommendations(
        widget.tmdbId,
        widget.isSeries,
      );
      if (!mounted) return;
      setState(() {
        _recommendations = recs;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  /// Volver al inicio: cierra TODAS las rutas (reproductor, página de
  /// enlaces, recomendadas) hasta la primera, que es la pantalla principal.
  void _goHome() {
    Navigator.of(context, rootNavigator: true).popUntil((r) => r.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        // Atrás de Android desde esta pantalla → inicio.
        _goHome();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 16, 0),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: _goHome,
                      tooltip: 'Volver al inicio',
                      icon: const Icon(Icons.home_rounded,
                          color: Color(0xFF00A3FF), size: 26),
                    ),
                    const SizedBox(width: 4),
                    const Expanded(
                      child: Text(
                        'RECOMENDADAS PARA TI',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 1.5,
                          fontSize: 16,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 2, 20, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    widget.isSeries
                        ? 'Porque viste ${widget.titleName}'
                        : 'Porque viste ${widget.titleName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white38, fontSize: 12.5),
                  ),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(
                            color: Color(0xFF00A3FF)),
                      )
                    : _recommendations.isEmpty
                        ? _buildEmpty()
                        : RefreshIndicator(
                            color: const Color(0xFF00A3FF),
                            backgroundColor: const Color(0xFF141414),
                            onRefresh: _load,
                            child: GridView.builder(
                              physics: const AlwaysScrollableScrollPhysics(),
                              padding: const EdgeInsets.fromLTRB(
                                  16, 12, 16, 12),
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount:
                                    MediaQuery.of(context).size.width > 600
                                        ? 5
                                        : 3,
                                childAspectRatio: 0.52,
                                crossAxisSpacing: 12,
                                mainAxisSpacing: 12,
                              ),
                              itemCount: _recommendations.length,
                              itemBuilder: (context, index) =>
                                  _buildPosterCard(
                                      _recommendations[index]),
                            ),
                          ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF00A3FF),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    onPressed: _goHome,
                    icon: const Icon(Icons.home_rounded, size: 20),
                    label: const Text(
                      'Volver al inicio',
                      style: TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 15),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmpty() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.movie_filter_outlined,
                color: Colors.white24, size: 52),
            const SizedBox(height: 14),
            const Text(
              'No encontramos recomendaciones para este título.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white38),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF00A3FF)),
              onPressed: _goHome,
              icon: const Icon(Icons.home_rounded, size: 20),
              label: const Text('Volver al inicio'),
            ),
          ],
        ),
      ),
    );
  }

  /// Póster de una recomendación: lo toca y abre su página inteligente
  /// (StreamListPage) de película o serie.
  Widget _buildPosterCard(Map<String, dynamic> rec) {
    final name = rec['name'] as String? ?? '';
    final poster = rec['poster'] as String? ?? '';
    final rating = (rec['rating'] as num?)?.toDouble() ?? 0.0;
    final isSeries = rec['isSeries'] as bool? ?? false;
    final recId = rec['id'] as String? ?? '';

    return GestureDetector(
      onTap: () {
        if (recId.isEmpty) return;
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => StreamListPage(
              movieName: name,
              poster: poster,
              tmdbId: recId,
              isSeries: isSeries,
            ),
          ),
        );
      },
      child: EnergyFlowBorder(
        borderRadius: 12,
        borderWidth: 1.2,
        backgroundColor: const Color(0xFF141414),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: ClipRRect(
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(11)),
                child: SizedBox(
                  width: double.infinity,
                  child: poster.isEmpty
                      ? const Center(
                          child: Icon(Icons.movie,
                              color: Colors.white24, size: 30))
                      : Image.network(
                          poster,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => const Center(
                            child: Icon(Icons.movie,
                                color: Colors.white24, size: 30),
                          ),
                        ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      const Icon(Icons.star_rounded,
                          color: Color(0xFFFFC107), size: 13),
                      const SizedBox(width: 2),
                      Text(
                        rating.toStringAsFixed(1),
                        style: const TextStyle(
                            color: Colors.white54, fontSize: 11),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

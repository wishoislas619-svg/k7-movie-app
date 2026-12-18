import 'package:movie_app/core/services/supabase_service.dart';
import '../../domain/entities/watch_history.dart';
import '../../domain/repositories/history_repository.dart';

class HistoryRepositorySupabaseImpl implements HistoryRepository {
  final _client = SupabaseService.client;
  static bool _directUrlColumnMissing = false;

  WatchHistory _fromRow(Map<String, dynamic> row) {
    var torrentHash = row['torrent_info_hash'] as String?;
    var directUrl = row['direct_url'] as String?;
    // Fallback: directUrl persistido en torrent_info_hash con prefijo "direct:"
    if ((directUrl == null || directUrl.isEmpty) && torrentHash != null && torrentHash.startsWith('direct:')) {
      directUrl = torrentHash.substring(7);
      torrentHash = null;
    }
    return WatchHistory(
      id: row['id'] as String,
      mediaId: row['media_id'] as String,
      episodeId: row['episode_id'] as String?,
      mediaType: row['media_type'] as String,
      lastPosition: row['last_position'] as int,
      totalDuration: row['total_duration'] as int,
      lastWatchedAt: DateTime.parse(row['updated_at'] as String),
      title: row['title'] as String? ?? '',
      imagePath: row['image_path'] as String? ?? '',
      subtitle: row['subtitle'] as String?,
      videoOptionId: row['video_option_id'] as String?,
      lastCastWasCast: row['last_cast_was_cast'] as bool? ?? false,
      castDeviceName: row['cast_device_name'] as String?,
      torrentInfoHash: torrentHash,
      torrentFileIdx: row['torrent_file_idx'] as int?,
      directUrl: directUrl,
    );
  }

  @override
  Future<List<WatchHistory>> getHistory() async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      print(
        '--- [HISTORIAL] Error: No se puede obtener historial porque no hay sesión ---',
      );
      return [];
    }

    try {
      print('--- [HISTORIAL] Cargando historial para el usuario: $userId ---');
      final data = await _client
          .from('user_watch_history')
          .select()
          .eq('user_id', userId)
          .order('updated_at', ascending: false);

      final list = (data as List).map((row) => _fromRow(row)).toList();
      print('--- [HISTORIAL] ${list.length} registros cargados con éxito ---');
      return list;
    } catch (e) {
      print('--- [HISTORIAL] ERROR al cargar desde Supabase: $e ---');
      return [];
    }
  }

  @override
  Future<WatchHistory?> getHistoryById(String id) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return null;

    try {
      // Primero buscar por episode_id (capítulo específico)
      final byEpisode = await _client
          .from('user_watch_history')
          .select()
          .eq('user_id', userId)
          .eq('episode_id', id)
          .maybeSingle();

      if (byEpisode != null) return _fromRow(byEpisode);

      // Si no encontró, buscar por media_id (película o serie completa)
      final byMedia = await _client
          .from('user_watch_history')
          .select()
          .eq('user_id', userId)
          .eq('media_id', id)
          .order('updated_at', ascending: false)
          .limit(1)
          .maybeSingle();

      if (byMedia != null) return _fromRow(byMedia);
    } catch (e) {
      print('--- [HISTORIAL] ERROR en getHistoryById: $e ---');
    }
    return null;
  }

  @override
  Future<void> saveHistory(WatchHistory history) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      print('--- [HISTORIAL] Error: No hay sesión de usuario activa ---');
      return;
    }

    // Fallback: si direct_url aún no existe en Supabase, persistir directUrl en torrent_info_hash con prefijo
    String? torrentHashForRow = history.torrentInfoHash;
    String? directUrlForRow = history.directUrl;
    if (_directUrlColumnMissing && directUrlForRow != null && (torrentHashForRow == null || torrentHashForRow.isEmpty)) {
      torrentHashForRow = 'direct:$directUrlForRow';
    }

    final isEpisode =
        history.episodeId != null && history.episodeId!.isNotEmpty;

    Map<String, dynamic> buildRow({required bool includeDirectUrl}) => {
          'user_id': userId,
          'media_id': history.mediaId,
          'episode_id': history.episodeId,
          'media_type': history.mediaType,
          'last_position': history.lastPosition,
          'total_duration': history.totalDuration,
          'updated_at': DateTime.now().toIso8601String(),
          'title': history.title,
          'image_path': history.imagePath,
          'subtitle': history.subtitle,
          'video_option_id': history.videoOptionId,
          'last_cast_was_cast': history.lastCastWasCast,
          'cast_device_name': history.castDeviceName,
          'torrent_info_hash': torrentHashForRow,
          'torrent_file_idx': history.torrentFileIdx,
          if (includeDirectUrl) 'direct_url': directUrlForRow,
        };

    try {
      print(
        '--- [HISTORIAL] Guardando progreso de ${history.title} '
        '(${isEpisode ? 'episodio ${history.episodeId}' : 'título'}) '
        'pos: ${history.lastPosition} ---',
      );
      // Un registro por capítulo: la clave incluye episode_id. Antes se
      // hacía upsert solo por (user_id, media_id) y todos los capítulos de
      // una serie compartían/sobrescribían el mismo progreso.
      await _client.from('user_watch_history').upsert(
            buildRow(includeDirectUrl: !_directUrlColumnMissing),
            onConflict: 'user_id, media_id, episode_id',
          );
      print('--- [HISTORIAL] Guardado con éxito en Supabase ---');
    } catch (e) {
      // Fallback si la columna direct_url aún no existe en Supabase (migración pendiente)
      if (e.toString().contains('direct_url')) {
        _directUrlColumnMissing = true;
        print('--- [HISTORIAL] direct_url no existe en Supabase, reintentando sin él: $e ---');
        try {
          await _client.from('user_watch_history').upsert(
                buildRow(includeDirectUrl: false),
                onConflict: 'user_id, media_id, episode_id',
              );
          print('--- [HISTORIAL] Guardado sin direct_url con éxito ---');
        } catch (e2) {
          print('--- [HISTORIAL] ERROR al guardar sin direct_url: $e2 ---');
        }
      } else {
        print('--- [HISTORIAL] ERROR al guardar en Supabase: $e ---');
      }
    }
  }

  @override
  Future<void> removeHistory(String id) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return;

    // Borra SOLO la fila seleccionada: antes se borraba por media_id y al
    // eliminar un capítulo se perdía el progreso de toda la serie.
    await _client
        .from('user_watch_history')
        .delete()
        .eq('user_id', userId)
        .eq('id', id);
  }

  @override
  Future<void> clearHistory() async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return;

    await _client.from('user_watch_history').delete().eq('user_id', userId);
  }
}

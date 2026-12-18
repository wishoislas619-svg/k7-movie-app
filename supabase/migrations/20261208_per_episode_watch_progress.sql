-- El progreso de las series inteligentes se guardaba con episode_id NULL,
-- por lo que TODOS los capítulos compartían la misma fila (unique user_id,
-- media_id). Se reemplaza esa restricción por:
--   * una fila por película (episode_id NULL) por usuario
--   * una fila por capítulo (episode_id NOT NULL) por usuario y serie
ALTER TABLE public.user_watch_history
  DROP CONSTRAINT IF EXISTS user_watch_history_user_id_media_id_key;

DROP INDEX IF EXISTS public.user_watch_history_user_id_media_id_key;

CREATE UNIQUE INDEX IF NOT EXISTS user_watch_history_user_movie_key
  ON public.user_watch_history (user_id, media_id)
  WHERE episode_id IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS user_watch_history_user_episode_key
  ON public.user_watch_history (user_id, media_id, episode_id)
  WHERE episode_id IS NOT NULL;

-- Índice único completo (NULL = mismo valor) para poder usar `upsert` con
-- onConflict (user_id, media_id, episode_id) tanto en películas como en
-- capítulos, sin carreras entre guardados.
CREATE UNIQUE INDEX IF NOT EXISTS user_watch_history_user_media_episode_key
  ON public.user_watch_history (user_id, media_id, episode_id)
  NULLS NOT DISTINCT;

import '../entities/movie.dart';

abstract class MovieRepository {
  Future<List<Movie>> getMovies();

  /// Busca en el catálogo la película cuyo `tmdb_id` coincide (tab K7MOVIE).
  Future<Movie?> getMovieByTmdbId(String tmdbId);

  Future<void> addMovie(Movie movie);
  Future<void> updateMovie(Movie movie);
  Future<void> deleteMovie(String id);
  Future<void> incrementViews(String id);
  
  Future<List<VideoOption>> getVideoOptions(String movieId);
  Future<void> addVideoOption(VideoOption option);
  Future<void> updateVideoOption(VideoOption option);
  Future<void> deleteVideoOption(String id);
}

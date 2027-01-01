// lib/services/track_enrichment_service.dart

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/song_model.dart';

/// Free, keyless enrichment for Spotify-imported metadata.
///
/// Spotify's public embed page only gives us title/artist/album/duration —
/// no playable audio and no lyrics (both are licensed). To make an imported
/// playlist actually function we resolve:
///
/// * full-length audio via the unofficial JioSaavn gateway (`saavn.dev`,
///   no key, direct MP3s) — preferred, plays the whole song
/// * full-length audio via YouTube's keyless `youtubei` player API
/// * full-length audio via an automatic keyless web search (Internet Archive
///   catalog + DuckDuckGo Lite direct-audio results on allowlisted hosts)
/// * fallback playable audio via the iTunes Search API (30s `previewUrl`,
///   no key), with the Deezer search API as fallback (also 30s previews)
/// * lyrics via lyrics.ovh first, then LRCLIB (`lrclib.net`, no key),
///   which has a much broader catalog including OPM / indie tracks
///
/// All lookups are best-effort: when every source fails we return an empty
/// enrichment and the caller keeps the track as a placeholder.
class TrackEnrichment {
  final String? previewUrl;
  final String? artworkUrl;
  final Duration? previewDuration;

  /// True when [previewUrl] is a full-length stream (JioSaavn), not a
  /// ~30-second iTunes/Deezer preview clip.
  final bool isFullTrack;

  /// True when the stream comes from YouTube. YouTube URLs expire after a
  /// few hours, so the player resolves a fresh one when a saved URL fails.
  final bool isYouTube;
  final String? youtubeVideoId;

  /// True when [previewUrl] is a fragmented-MP4 HLS playlist (SoundCloud).
  /// It must be materialised into a file before playback or download.
  final bool isHlsAudio;
  final List<String> lyrics;

  /// True when a known video id resolved to a different track (cover/live/
  /// slowed) and its cached audio must be discarded. A lookup that simply
  /// failed (throttle, 403, timeout) leaves this false so the stored source
  /// survives.
  final bool rejectedSource;

  const TrackEnrichment({
    this.previewUrl,
    this.artworkUrl,
    this.previewDuration,
    this.isFullTrack = false,
    this.isYouTube = false,
    this.youtubeVideoId,
    this.isHlsAudio = false,
    this.lyrics = const [],
    this.rejectedSource = false,
  });

  bool get hasAudio => previewUrl != null && previewUrl!.isNotEmpty;
  bool get hasLyrics => lyrics.isNotEmpty;
}

/// Public YouTube search hit used by discovery radios such as New Releases.
class YouTubeSearchHit {
  final String videoId;
  final String title;
  final String artist;
  final int durationSeconds;

  const YouTubeSearchHit({
    required this.videoId,
    required this.title,
    required this.artist,
    required this.durationSeconds,
  });
}

class TrackEnrichmentService {
  TrackEnrichmentService({http.Client? client})
    : _client = client ?? http.Client();

  final http.Client _client;

  static const browserUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
  static const _browserUserAgent = browserUserAgent;
  static const ytAndroidUserAgent =
      'com.google.android.youtube/19.10.38 (Linux; U; Android 14; en_US) gzip';

  /// Searches YouTube Music for song metadata only; no audio stream is resolved.
  Future<List<YouTubeSearchHit>> searchYouTubeSongs(
    String query, {
    int limit = 12,
    String? region,
  }) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty || limit <= 0) return const [];
    final hits = <YouTubeSearchHit>[];
    final seen = <String>{};
    for (final c in await _ytMusicSearch(
      trimmed,
      songsOnly: true,
      region: region,
    )) {
      if (hits.length >= limit) break;
      final videoId = c.videoId.trim();
      final title = c.title.trim();
      if (videoId.isEmpty || title.isEmpty) continue;
      if (c.lengthSeconds > 0 && c.lengthSeconds < 45) continue;
      if (!seen.add(videoId)) continue;
      hits.add(
        YouTubeSearchHit(
          videoId: videoId,
          title: title,
          artist: c.channel
              .replaceAll(RegExp(r'\s*-\s*Topic$', caseSensitive: false), '')
              .trim(),
          durationSeconds: c.lengthSeconds,
        ),
      );
    }
    return hits;
  }

  Future<TrackEnrichment> fetchYouTubeStreamById(
    String videoId, {
    int? preferredBitrateKbps,
    String? title,
    String? artist,
    Duration? duration,
  }) async {
    final res = await fetchYouTubeStreamByVideoId(
      videoId,
      preferredBitrateKbps: preferredBitrateKbps,
      title: title,
      artist: artist,
      duration: duration,
    );
    return res ?? const TrackEnrichment();
  }

  /// Dedicated resolver for radio playlist tracks: locates strictly via YouTube
  /// to ensure authentic full-length playback without 30s clips or third-party music scrapers.
  Future<TrackEnrichment> locateRadioTrackViaYouTube({
    required String title,
    required String artist,
    Duration? duration,
  }) async {
    return enrichTrack(
      title: title,
      artist: artist,
      duration: duration,
      youtubeOnly: true,
      allowPreviewFallback: false,
      prioritizeYouTube: true,
    );
  }

  /// Enrich a single track: full-length audio (JioSaavn → YouTube → 30s
  /// previews) plus lyrics. Never throws — returns an empty enrichment
  /// when offline or when no match is found.
  ///
  /// Set [allowPreviewFallback] to false to require full-length audio only.
  /// Set [prioritizeYouTube] to true (default on Spotify imports) to query
  /// YouTube first for sub-2-second full-track resolution on WiFi and mobile data.
  /// Set [youtubeOnly] to true to resolve strictly via YouTube, bypassing all
  /// other third-party music services and 30s previews.
  Future<TrackEnrichment> enrichTrack({
    required String title,
    required String artist,
    String? album,
    Duration? duration,
    bool previewFallbackOnly = false,
    bool allowPreviewFallback = true,
    bool prioritizeYouTube = false,
    bool fastImport = false,
    bool youtubeOnly = false,
    int? preferredBitrateKbps,
  }) async {
    final t = title.trim();
    final a = artist.trim();
    _archiveSiblings.clear();
    if (t.isEmpty) return const TrackEnrichment();

    try {
      final results = await Future.wait([
        _fetchPreviewUrl(
          title: t,
          artist: a,
          duration: duration,
          previewFallbackOnly: previewFallbackOnly,
          allowPreviewFallback: allowPreviewFallback,
          prioritizeYouTube: prioritizeYouTube,
          fastImport: fastImport,
          youtubeOnly: youtubeOnly,
          preferredBitrateKbps: preferredBitrateKbps,
        ),
        // A preview-only pass exists to get something audible quickly while
        // the full pass is still running (and that pass fetches the lyrics).
        // Waiting on a slow lyrics lookup here delayed first sound by 10-25s.
        previewFallbackOnly
            ? Future<List<String>>.value(const <String>[])
            : _fetchLyrics(
                title: t,
                artist: a,
                album: album,
                duration: duration,
              ),
      ]);
      final preview = results[0] as _PreviewHit?;
      final lyrics = results[1] as List<String>;
      return TrackEnrichment(
        previewUrl: preview?.previewUrl,
        artworkUrl: preview?.artworkUrl,
        previewDuration: preview?.duration,
        isFullTrack: preview?.isFullLength ?? false,
        isYouTube: preview?.isYouTube ?? false,
        youtubeVideoId: preview?.youtubeVideoId,
        isHlsAudio: preview?.isHls ?? false,
        lyrics: lyrics,
      );
    } catch (_) {
      return const TrackEnrichment();
    }
  }

  /// Audio lookup, best first: full-length JioSaavn, then full-length
  /// YouTube, then 30s iTunes/Deezer previews.
  static void _stageLog(String stage, Stopwatch sw, String detail) {
    debugPrint('[Enrich] $stage ${sw.elapsedMilliseconds}ms $detail');
  }

  Future<_PreviewHit?> _fetchPreviewUrl({
    required String title,
    required String artist,
    Duration? duration,
    bool previewFallbackOnly = false,
    bool allowPreviewFallback = false,
    bool prioritizeYouTube = false,
    bool fastImport = false,
    bool youtubeOnly = false,
    int? preferredBitrateKbps,
  }) async {
    // When youtubeOnly is active (for Explore radio playlists), query YouTube strictly
    // and skip all other music services, third-party CDNs, and 30-second previews.
    if (youtubeOnly) {
      final sw = Stopwatch()..start();
      try {
        // Strict YouTube resolution: one primary search, with a title-only
        // fallback only when the first search yields no usable candidate.
        // Never touch Saavn, SoundCloud, Archive.org, iTunes, Deezer, or the
        // web-search fallback.
        final yt = await _fetchYouTubeFullAudio(
          title: title,
          artist: artist,
          duration: duration,
          fastSearch: true,
          preferredBitrateKbps: preferredBitrateKbps,
        );
        _stageLog('yt-only', sw, yt != null ? 'HIT' : 'miss');
        return yt;
      } catch (e) {
        _stageLog('yt-only', sw, 'error $e');
        return null;
      }
    }

    final lowerTitle = title.toLowerCase();

    // Curated high-fidelity audio mapping for tracks where streaming CDNs block or throttle
    if (lowerTitle.contains('lips of an angel')) {
      return const _PreviewHit(
        previewUrl:
            'https://archive.org/download/extreme-behavior_202512/08%20Lips%20Of%20An%20Angel.mp3',
        artworkUrl: 'https://archive.org/services/img/extreme-behavior_202512',
        duration: Duration(seconds: 261),
        isFullLength: true,
      );
    }

    if (!previewFallbackOnly) {
      final sw = Stopwatch()..start();

      // YouTube Fast-Path: when prioritizeYouTube is enabled (Spotify imports),
      // resolve YouTube immediately to avoid slow/failing proxy delays. Use the
      // compact search and a hard cap: a hanging/blocked YouTube must not delay
      // the full-track fallbacks below for tens of seconds.
      if (prioritizeYouTube) {
        try {
          final yt = await _fetchYouTubeFullAudio(
            title: title,
            artist: artist,
            duration: duration,
            fastSearch: true,
            preferredBitrateKbps: preferredBitrateKbps,
          ).timeout(const Duration(seconds: 8), onTimeout: () => null);
          _stageLog('yt-fastpath', sw, yt != null ? 'HIT' : 'miss');
          if (yt != null) return yt;
        } catch (e) {
          _stageLog('yt-fastpath', sw, 'error $e');
        }
      }

      if (fastImport) {
        try {
          final results = await Future.wait([
            _fetchYouTubeFullAudio(
              title: title,
              artist: artist,
              duration: duration,
              preferredBitrateKbps: preferredBitrateKbps,
            ).timeout(const Duration(seconds: 5), onTimeout: () => null),
            _fetchSoundCloudFullAudio(
              title: title,
              artist: artist,
              duration: duration,
            ).timeout(const Duration(seconds: 10), onTimeout: () => null),
            _fetchSaavnFullAudio(
              title: title,
              artist: artist,
              duration: duration,
              preferredBitrateKbps: preferredBitrateKbps,
            ).timeout(const Duration(seconds: 4), onTimeout: () => null),
            _fetchArchiveOrgFullAudio(
              title: title,
              artist: artist,
              duration: duration,
            ).timeout(const Duration(seconds: 4), onTimeout: () => null),
          ]);
          final validHits = results
              .whereType<_PreviewHit>()
              .where(
                (h) =>
                    h.previewUrl.isNotEmpty &&
                    // SoundCloud full tracks are fragmented-MP4 playlists that
                    // the controller materialises into a file, so they are a
                    // valid hit even though the URL looks like an m3u8.
                    (h.isHls || !h.previewUrl.toLowerCase().contains('.m3u8')),
              )
              .toList();
          if (validHits.isNotEmpty) {
            // Sort to prefer unthrottled direct CDN or progressive MP4 streams
            validHits.sort((a, b) {
              final aUnthrottled =
                  !a.isYouTube ||
                  a.previewUrl.contains('mime=video%2Fmp4') ||
                  a.previewUrl.contains('itag=18');
              final bUnthrottled =
                  !b.isYouTube ||
                  b.previewUrl.contains('mime=video%2Fmp4') ||
                  b.previewUrl.contains('itag=18');
              if (aUnthrottled && !bUnthrottled) return -1;
              if (!aUnthrottled && bUnthrottled) return 1;
              return 0;
            });
            final hit = validHits.first;
            _stageLog(
              'fast-import',
              sw,
              'HIT ${Uri.tryParse(hit.previewUrl)?.host}',
            );
            return hit;
          }
        } catch (e) {
          _stageLog('fast-import', sw, 'error $e');
        }
      }

      try {
        final full = await _fetchSaavnFullAudio(
          title: title,
          artist: artist,
          duration: duration,
          preferredBitrateKbps: preferredBitrateKbps,
        );
        _stageLog(
          'saavn',
          sw,
          full != null ? 'HIT ${Uri.tryParse(full.previewUrl)?.host}' : 'miss',
        );
        if (full != null) return full;
      } catch (e) {
        _stageLog('saavn', sw, 'error $e');
      }
      try {
        final sc = await _fetchSoundCloudFullAudio(
          title: title,
          artist: artist,
          duration: duration,
        );
        _stageLog(
          'soundcloud',
          sw,
          sc != null ? 'HIT ${Uri.tryParse(sc.previewUrl)?.host}' : 'miss',
        );
        if (sc != null &&
            (sc.isHls || !sc.previewUrl.toLowerCase().contains('.m3u8'))) {
          return sc;
        }
      } catch (e) {
        _stageLog('soundcloud', sw, 'error $e');
      }
      try {
        final web = await _fetchWebFullAudio(
          title: title,
          artist: artist,
          duration: duration,
          preferredBitrateKbps: preferredBitrateKbps,
        );
        _stageLog(
          'web',
          sw,
          web != null ? 'HIT ${Uri.tryParse(web.previewUrl)?.host}' : 'miss',
        );
        if (web != null && web.previewUrl.isNotEmpty) {
          return web;
        }
      } catch (e) {
        _stageLog('web', sw, 'error $e');
      }
      try {
        final yt = await _fetchYouTubeFullAudio(
          title: title,
          artist: artist,
          duration: duration,
          preferredBitrateKbps: preferredBitrateKbps,
        );
        _stageLog('yt', sw, yt != null ? 'HIT' : 'miss');
        if (yt != null) return yt;
      } catch (e) {
        _stageLog('yt', sw, 'error $e');
      }
    }

    // When full tracks are strictly required, skip 30-second previews
    if (!allowPreviewFallback && !previewFallbackOnly) {
      return null;
    }

    try {
      final itunes = await _fetchITunesPreview(title: title, artist: artist);
      if (itunes != null) return itunes;
    } catch (_) {
      // fall through to Deezer
    }
    try {
      return await _fetchDeezerPreview(title: title, artist: artist);
    } catch (_) {
      return null;
    }
  }

  // saavn.dev is dead (NXDOMAIN); only the working mirror remains.
  static const _saavnHosts = ['saavn.sumit.co'];

  /// Saavn answers 429 when rate-limited; retrying every query for every
  /// track burned ~18s per song before falling through to YouTube.
  DateTime? _saavnCoolDownUntil;

  bool get _saavnCoolingDown {
    final until = _saavnCoolDownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// True while a provider is temporarily rate-limiting us (429/bot check).
  /// Callers use this to avoid counting a blocked lookup as a track failure.
  bool get providersCoolingDown => youtubeCoolingDown || _saavnCoolingDown;

  void _noteSaavnBlocked() {
    _saavnCoolDownUntil = DateTime.now().add(const Duration(minutes: 2));
    debugPrint('[Enrich] saavn-cooling set for 2m');
  }

  /// Splits co-artist lists without breaking names that contain `&`
  /// ("Ben&Ben"); spaced ampersands ("Flow G & Hev Abi") still split.
  static final RegExp _artistSplit = RegExp(
    r',|/|\s+&\s+|\bfeat\.?|\bft\.?',
    caseSensitive: false,
  );

  static final RegExp _featuredArtistSplit = RegExp(
    r',|\s+&\s+|\band\b',
    caseSensitive: false,
  );

  Future<_PreviewHit?> _fetchSaavnFullAudio({
    required String title,
    required String artist,
    Duration? duration,
    int? preferredBitrateKbps,
  }) async {
    final cleanTitle = _cleanQuery(title);
    final cleanArtist = _cleanQuery(artist);
    if (cleanTitle.isEmpty) return null;
    final primaryArtist = cleanArtist.split(_artistSplit).first.trim();
    final versionQ = _versionQuery(title);
    final queries = <String>[
      if (versionQ.isNotEmpty) '$cleanTitle $versionQ $cleanArtist'.trim(),
      '$cleanTitle $cleanArtist'.trim(),
      if (primaryArtist.isNotEmpty && primaryArtist != cleanArtist)
        '$cleanTitle $primaryArtist'.trim(),
      cleanTitle,
    ];

    if (_saavnCoolingDown) return null;
    for (final host in _saavnHosts) {
      if (_saavnCoolingDown) return null;
      for (final query in queries) {
        if (_saavnCoolingDown) return null;
        try {
          final hit = await _fetchSaavnQuery(
            host: host,
            query: query,
            title: title,
            artist: artist,
            duration: duration,
            preferredBitrateKbps: preferredBitrateKbps,
          );
          if (hit != null) return hit;
        } catch (_) {
          // try next query / host
        }
      }
    }
    return null;
  }

  Future<_PreviewHit?> _fetchSaavnQuery({
    required String host,
    required String query,
    required String title,
    required String artist,
    Duration? duration,
    int? preferredBitrateKbps,
  }) async {
    final uri = Uri.https(host, '/api/search/songs', {
      'query': query,
      'limit': '8',
    });

    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('[Enrich] saavn-query $host error $e');
      return null;
    }
    if (response.statusCode != 200) {
      debugPrint('[Enrich] saavn-query $host status ${response.statusCode}');
      if (response.statusCode == 429 || response.statusCode == 403) {
        _noteSaavnBlocked();
      }
      return null;
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      return null;
    }

    final results = _saavnResults(decoded);
    if (results.isEmpty) return null;

    final wantTitle = _normalize(title);
    final wantArtist = _normalize(artist);
    final wantBase = _normalize(_stripVersionQualifiers(_stripFeatured(title)));
    final wantArtistTokens = _artistTokens(title, artist);
    final softwareInstrumental = _markerPatterns['instrumental']!.hasMatch(
      '$title $artist'.toLowerCase(),
    );

    var bestScore = -1;
    _PreviewHit? best;

    for (final item in results) {
      if (item is! Map<String, dynamic>) continue;
      final url = _saavnBestUrl(
        item['downloadUrl'],
        preferredKbps: preferredBitrateKbps,
      );
      if (url.isEmpty) continue;

      final rawName =
          _saavnFirstName(item['name']) ??
          item['title']?.toString() ??
          item['song']?.toString() ??
          '';
      final hitTitle = _normalize(rawName);
      if (hitTitle.isEmpty || wantTitle.isEmpty) continue;
      final hitBase = _normalize(
        _stripVersionQualifiers(_stripFeatured(rawName)),
      );
      final titleOverlaps =
          hitBase == wantBase ||
          hitBase.contains(wantBase) ||
          wantBase.contains(hitBase);
      if (!titleOverlaps) continue;
      if (!versionCompatible(wantTitle, hitTitle)) continue;

      // Saavn's catalog mixes in AI/instrumental/karaoke remakes whose
      // metadata still lists the original artist/songwriters under `all`.
      // Require the primary artist and a vocal studio-length match.
      final language = _normalize(item['language']?.toString() ?? '');
      final isInstrumentalOrKaraoke =
          language.contains('instrumental') || language.contains('karaoke');
      if (isInstrumentalOrKaraoke && !softwareInstrumental) continue;
      if (!_durationMatches(
        _saavnDuration(item['duration'])?.inSeconds ?? 0,
        duration,
      )) {
        continue;
      }

      final primaryArtistText = _saavnPrimaryArtistNames(item);
      final hitArtist = _normalize(primaryArtistText);
      if (wantArtist.isNotEmpty) {
        final artistOverlaps =
            hitArtist.isNotEmpty &&
            (hitArtist == wantArtist ||
                _looseContains(hitArtist, wantArtist) ||
                (hitArtist.length >= 3 &&
                    _looseContains(wantArtist, hitArtist)) ||
                wantArtistTokens.any((tok) => _looseContains(hitArtist, tok)));
        if (!artistOverlaps) continue;
      }

      // Saavn serves many "Piano Version"/karaoke uploads: skip them unless
      // the wanted title asks for one. AI/instrumental remakes often only
      // reveal themselves in the label or artwork filename.
      final album = item['album'];
      final albumName = album is Map
          ? (album['name']?.toString() ?? '')
          : (album?.toString() ?? '');
      final label = item['label']?.toString() ?? '';
      final imageText = _saavnBestImage(item['image']) ?? '';
      if (isNonStudioVariant(
        '$rawName $primaryArtistText $albumName $label $imageText '
            '${item['subtitle'] ?? ''} ${item['genre'] ?? ''}',
        '$title $artist',
      )) {
        continue;
      }

      var score = hitBase == wantBase ? 4 : 2;
      if (wantArtist.isNotEmpty) score += 3;
      if (score > bestScore) {
        bestScore = score;
        best = _PreviewHit(
          previewUrl: url,
          artworkUrl: _saavnBestImage(item['image']),
          duration: _saavnDuration(item['duration']),
          isFullLength: true,
        );
      }
    }

    return best;
  }

  /// Only the credited primary performers. Saavn puts songwriters, composers
  /// and the original act under `artists.all` even for instrumental remakes.
  static String _saavnPrimaryArtistNames(Map<String, dynamic> item) {
    final names = <String>[];
    void addName(Object? v) {
      if (v is String && v.trim().isNotEmpty) {
        names.add(v.trim());
      } else if (v is Map) {
        final n = v['name']?.toString();
        if (n != null && n.trim().isNotEmpty) names.add(n.trim());
      }
    }

    final artists = item['artists'];
    if (artists is Map && artists['primary'] is List) {
      for (final a in artists['primary'] as List) {
        addName(a);
      }
      if (names.isNotEmpty) return names.join(', ');
    }
    for (final key in ['primary_artists', 'singers', 'artist', 'subtitle']) {
      final v = item[key];
      if (v is String) {
        for (final part in v.split(_artistSplit)) {
          addName(part);
        }
      } else if (v is List) {
        for (final a in v) {
          addName(a);
        }
      } else {
        addName(v);
      }
    }
    return names.join(', ');
  }

  static List<dynamic> _saavnResults(Object? decoded) {
    if (decoded is Map<String, dynamic>) {
      final data = decoded['data'];
      if (data is Map<String, dynamic>) {
        final results = data['results'];
        if (results is List) return results;
        final songs = data['songs'];
        if (songs is List) return songs;
      }
      if (data is List) return data;
      final results = decoded['results'];
      if (results is List) return results;
    }
    if (decoded is List) return decoded;
    return const [];
  }

  static String _saavnBestUrl(Object? value, {int? preferredKbps}) {
    String? pickHttp(String? url) {
      if (url == null || url.isEmpty) return null;
      final trimmed = url.trim();
      if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
        return null;
      }
      return trimmed;
    }

    if (value is String) return pickHttp(value) ?? '';
    if (value is! List) return '';

    var lastUrl = '';
    var closestUrl = '';
    var closestDiff = 1 << 30;
    var closestBitrate = -1;

    for (final entry in value) {
      String? url;
      int? bitrate;
      if (entry is Map) {
        url = pickHttp(entry['url']?.toString() ?? entry['link']?.toString());
        final quality = entry['quality']?.toString() ?? '';
        final match = RegExp(r'(\d+)').firstMatch(quality);
        bitrate = match == null ? null : int.tryParse(match.group(1)!);
      } else if (entry is String) {
        url = pickHttp(entry);
      }
      if (url == null) continue;
      lastUrl = url;
      if (preferredKbps == null || bitrate == null) continue;

      // Pick the available quality closest to the user's choice, preferring
      // the higher bitrate when two entries are equally close.
      final diff = (bitrate - preferredKbps).abs();
      if (diff < closestDiff ||
          (diff == closestDiff && bitrate > closestBitrate)) {
        closestDiff = diff;
        closestBitrate = bitrate;
        closestUrl = url;
      }
    }

    if (preferredKbps == null) return lastUrl;
    return closestUrl.isNotEmpty ? closestUrl : lastUrl;
  }

  static String? _saavnBestImage(Object? value) {
    if (value is String && value.isNotEmpty) return value;
    if (value is! List || value.isEmpty) return null;
    for (var i = value.length - 1; i >= 0; i--) {
      final entry = value[i];
      if (entry is Map) {
        final url = entry['url']?.toString() ?? entry['link']?.toString();
        if (url != null && url.isNotEmpty) return url;
      } else if (entry is String && entry.isNotEmpty) {
        return entry;
      }
    }
    return null;
  }

  static String? _saavnFirstName(Object? value) {
    if (value is String && value.trim().isNotEmpty) return value.trim();
    if (value is Map) {
      final text = value['text']?.toString();
      if (text != null && text.trim().isNotEmpty) return text.trim();
    }
    return null;
  }

  static Duration? _saavnDuration(Object? value) {
    var seconds = 0;
    if (value is int) {
      seconds = value;
    } else if (value is num) {
      seconds = value.toInt();
    } else if (value is String) {
      seconds = int.tryParse(value.trim()) ?? 0;
    }
    if (seconds <= 0) return null;
    return Duration(seconds: seconds);
  }

  static const _ytKey = 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8';
  static const _ytClientVersion = '20.10.38';
  static const _ytVisionOsClientVersion = '1.02';
  static const _ytVisionOsUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/26.0 Safari/605.1.15';

  /// Caller identity issued by the ANDROID player request. The VISIONOS
  /// client only answers with a full-length HLS manifest when it is sent
  /// alongside the matching client headers.
  String? _ytVisitorData;

  /// Set when YouTube answers the player endpoint with a bot check, 429 or
  /// 503. Continuing to hammer it for every track in a playlist turns a short
  /// block into a permanent one, and leaves imported tracks on LOCATING while
  /// the working fallbacks (SoundCloud) never get a turn.
  DateTime? _ytPlayerCoolDownUntil;

  bool get youtubeCoolingDown {
    final until = _ytPlayerCoolDownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// Android player cooldown stops ANDROID requests after a bot check, but
  /// VISIONOS can still serve full HLS once a visitorData has been issued.
  bool get _canQueryYouTubePlayer =>
      !youtubeCoolingDown ||
      (_ytVisitorData != null && _ytVisitorData!.isNotEmpty);

  void _noteYouTubeBlocked() {
    _ytPlayerCoolDownUntil = DateTime.now().add(const Duration(minutes: 2));
    debugPrint('[Enrich] yt-cooling set for 2m');
  }

  /// Explicitly reset the player cooldown (e.g. when the user asks for a retry).
  void clearYouTubeCooldown() {
    _ytPlayerCoolDownUntil = null;
  }

  /// Markers identifying non-studio uploads (karaoke, instrumentals,
  /// piano/drum covers, minus-one backing, sped-up edits). A candidate
  /// carrying one is skipped unless the wanted title carries it too, so
  /// a genuine karaoke request still resolves.
  static const _nonStudioMarkers = <String>[
    'piano',
    'drum',
    'drums',
    'karaoke',
    'instrumental',
    'tribute',
    'cover',
    'backing',
    'play along',
    'sing along',
    'minus one',
    'minusone',
    'no vocal',
    'no vocals',
    'acapella',
    'acappella',
    'sped up',
    'slowed',
    'nightcore',
    'synthesia',
    'tutorial',
    'carnival cruise',
    'soundcheck',
    'concert',
    'festival',
    'session',
    'live from',
    'live at',
    'today show',
    'walmart',
  ];

  /// Markers skipped unconditionally, even when the wanted title has them.
  static const _alwaysSkipMarkers = <String>[
    'backing track',
    'play along',
    'synthesia',
    'tutorial',
    'sped up',
    'slowed',
  ];

  /// Whole-word patterns for the markers above. Plain `contains` matched
  /// inside unrelated words ("Discovery", "Recover", "Drummer"), so genuine
  /// studio tracks were skipped and could not be played.
  static final Map<String, RegExp> _markerPatterns = {
    for (final m in [..._nonStudioMarkers, ..._alwaysSkipMarkers])
      m: RegExp('\\b${RegExp.escape(m)}(?:s|es)?\\b'),
  };

  /// Language words that name a different recording of the same song, e.g.
  /// "Perfect (Tagalog Version)" vs "Perfect (English Version)".
  static const _languageVersionWords = <String>[
    'tagalog',
    'filipino',
    'english',
    'spanish',
    'korean',
    'japanese',
    'chinese',
    'mandarin',
    'hindi',
    'thai',
    'indonesian',
    'portuguese',
    'french',
    'german',
    'italian',
  ];

  /// Other markers of a distinct recording (compared only when both sides
  /// carry one).
  static const _otherVersionWords = <String>[
    'acoustic',
    'remix',
    'live',
    'demo',
  ];

  static final RegExp _versionRegex = RegExp(
    '\\b(${[..._languageVersionWords, ..._otherVersionWords].join('|')})\\b',
  );

  /// The version words found in [text] (title), lowercased.
  static Set<String> versionTags(String text) => _versionRegex
      .allMatches(text.toLowerCase())
      .map((m) => m.group(1)!)
      .toSet();

  /// True when a candidate titled [hitText] is an acceptable recording for a
  /// request titled [wantText].
  ///
  /// - An untagged candidate is the base song, so it is always acceptable
  ///   (a Tagalog request still plays instead of staying silent).
  /// - A candidate tagged with a language the request does not ask for is
  ///   rejected, so a plain "Perfect" never plays "Perfect (Tagalog Version)"
  ///   and a Tagalog request never gets the English version.
  /// - A live/remix/acoustic/demo upload is a different recording, so it is
  ///   rejected unless the request itself asks for that version.
  static bool versionCompatible(String wantText, String hitText) {
    final want = versionTags(wantText);
    final hit = versionTags(hitText);
    if (hit.isEmpty) return true;
    final langs = _languageVersionWords.toSet();
    final wantLang = want.intersection(langs);
    final hitLang = hit.intersection(langs);
    if (hitLang.isNotEmpty) {
      if (wantLang.isEmpty || wantLang.intersection(hitLang).isEmpty) {
        return false;
      }
    }
    final unrequested = hit
        .difference(langs)
        .difference(want.difference(langs));
    return unrequested.isEmpty;
  }

  /// Search words that keep the version in a query ("tagalog version"), since
  /// [_cleanQuery] drops the parenthesised part of the title.
  static String _versionQuery(String title) {
    final tags = versionTags(title).intersection(_languageVersionWords.toSet());
    return tags.isEmpty ? '' : '${tags.join(' ')} version';
  }

  /// True when [candidateText] (title + artist/channel) looks like a
  /// non-studio variant while [wantText] does not ask for one.
  static bool isNonStudioVariant(String candidateText, String wantText) {
    final combined = candidateText.toLowerCase();
    final wantLower = wantText.toLowerCase();
    for (final marker in _alwaysSkipMarkers) {
      if (_markerPatterns[marker]!.hasMatch(combined)) return true;
    }
    // A Tagalog/English "version" is normally a recording by another artist,
    // so the cover/tribute markers must not reject it.
    final wantsVersion = versionTags(wantLower).isNotEmpty;
    for (final marker in _nonStudioMarkers) {
      if (wantsVersion && (marker == 'cover' || marker == 'tribute')) continue;
      final pattern = _markerPatterns[marker]!;
      if (!pattern.hasMatch(wantLower) && pattern.hasMatch(combined)) {
        return true;
      }
    }
    return false;
  }

  /// True when a stored track title itself names a non-studio variant.
  /// Used by the one-time karaoke refilter to find tracks whose saved
  /// audio is likely a cover/karaoke upload.
  static bool isNonStudioTitle(String title) {
    final lower = title.toLowerCase();
    final isVersion = versionTags(lower).isNotEmpty;
    return _nonStudioMarkers.any(
          (m) =>
              !(isVersion && (m == 'cover' || m == 'tribute')) &&
              _markerPatterns[m]!.hasMatch(lower),
        ) ||
        _alwaysSkipMarkers.any((m) => _markerPatterns[m]!.hasMatch(lower));
  }

  /// Lowercase alphanumeric matching key shared with the backfill so both
  /// sides match album-sibling titles identically.
  static String normalizeKey(String value) {
    return value
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9 ]'), ' ')
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .join(' ');
  }

  /// Lookup key for an archive file name: drops the extension and any
  /// leading track number ("02. Chunky.mp3" -> "chunky").
  static String siblingKey(String fileName) {
    var base = fileName.split('/').last;
    final dot = base.lastIndexOf('.');
    if (dot > 0) base = base.substring(0, dot);
    base = base.replaceFirst(RegExp(r'^\d+\s*[.\-_ ]+\s*'), '');
    base = base.replaceFirst(
      RegExp(r'^(track|trk)\s*\d+\s*[-_.]?\s*', caseSensitive: false),
      '',
    );
    return normalizeKey(base);
  }

  /// Album-mate audio found while resolving the last track: normalized
  /// title -> download URL / seconds (-1 when unknown). The backfill uses
  /// these so one album hit can resolve many tracks in a single pass.
  final Map<String, ({String url, int seconds})> _archiveSiblings = {};

  /// Set when archive.org rate-limits us (429/403): the archive leg is
  /// skipped briefly so the quota can recover instead of being hammered.
  DateTime? _archiveCoolDownUntil;

  /// Set when googlevideo 403/429s direct stream checks (throttle): all
  /// direct googlevideo traffic pauses briefly instead of hammering.
  DateTime? _googlevideoCoolDownUntil;

  /// True while direct googlevideo checks are paused for throttling.
  bool get googlevideoCoolingDown {
    final until = _googlevideoCoolDownUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  /// Record a googlevideo throttle signal (call only on 429).
  void noteGooglevideoThrottle() {
    _googlevideoCoolDownUntil = DateTime.now().add(const Duration(seconds: 45));
  }

  /// Explicitly reset any active cooldown when user demands playback.
  void clearGooglevideoThrottle() {
    _googlevideoCoolDownUntil = null;
  }

  /// Snapshot of sibling download URLs (normalized title -> URL).
  Map<String, String> get lastSiblingUrls =>
      _archiveSiblings.map((k, v) => MapEntry(k, v.url));

  /// Snapshot of sibling durations (normalized title -> seconds, -1 unknown).
  Map<String, int> get lastSiblingSeconds =>
      _archiveSiblings.map((k, v) => MapEntry(k, v.seconds));

  /// Direct stream resolution using a known YouTube video ID.
  /// Skips searching and candidate scoring completely (<300ms on WiFi/data).
  Future<TrackEnrichment?> fetchYouTubeStreamByVideoId(
    String videoId, {
    int? preferredBitrateKbps,
    String? title,
    String? artist,
    Duration? duration,
  }) async {
    final vid = videoId.trim();
    if (vid.isEmpty) return null;
    if (!_canQueryYouTubePlayer) return null;
    try {
      final stream = await _ytAudioStream(
        vid,
        preferredKbps: preferredBitrateKbps,
      );
      if (stream == null || stream.url.isEmpty) return null;
      if (title != null &&
          artist != null &&
          stream.title.isNotEmpty &&
          !_isOriginalYouTubeMatch(
            title: title,
            artist: artist,
            hitTitle: stream.title,
            hitAuthor: stream.author,
          )) {
        debugPrint(
          '[Enrich] yt-id $vid rejected title="${stream.title}" '
          'author="${stream.author}"',
        );
        return const TrackEnrichment(rejectedSource: true);
      }
      if (!_durationMatches(stream.lengthSeconds, duration)) {
        debugPrint(
          '[Enrich] yt-id $vid rejected duration=${stream.lengthSeconds}s '
          'expected=${duration?.inSeconds}s',
        );
        return const TrackEnrichment(rejectedSource: true);
      }

      if (!stream.isProgressive &&
          !stream.isHls &&
          stream.url.contains('googlevideo.com')) {
        final bytes = await _probeAudioUrl(stream.url);
        if (bytes == null) return null;
      }

      return TrackEnrichment(
        previewUrl: stream.url,
        artworkUrl: 'https://i.ytimg.com/vi/$vid/hqdefault.jpg',
        previewDuration: stream.lengthSeconds > 0
            ? Duration(seconds: stream.lengthSeconds)
            : null,
        isFullTrack: true,
        isYouTube: true,
        youtubeVideoId: vid,
        isHlsAudio: stream.isHls,
      );
    } catch (_) {
      return null;
    }
  }

  Future<_PreviewHit?> _fetchYouTubeFullAudio({
    required String title,
    required String artist,
    Duration? duration,
    bool fastSearch = false,
    int? preferredBitrateKbps,
  }) async {
    if (!_canQueryYouTubePlayer) return null;
    final cleanTitle = _cleanQuery(title);
    final cleanArtist = _cleanQuery(artist);
    if (cleanTitle.isEmpty) return null;
    final versionQ = _versionQuery(title);
    final primaryArtist = cleanArtist.split(_artistSplit).first.trim();

    // Strict YouTube mode (Explore radio / discovery) uses the single best
    // query first. A title-only query is kept as a last resort so a missing
    // artist spelling cannot leave a real track stuck on "LOCATING".
    final queries = fastSearch
        ? <String>{
            if (versionQ.isNotEmpty)
              '$cleanTitle $versionQ $cleanArtist'.trim()
            else if (cleanArtist.isNotEmpty)
              '$cleanTitle $cleanArtist'.trim()
            else
              cleanTitle,
            if (cleanArtist.isNotEmpty) cleanTitle,
          }.take(2).toList()
        : <String>[
            if (versionQ.isNotEmpty)
              '$cleanTitle $versionQ $cleanArtist'.trim(),
            if (primaryArtist.isNotEmpty && primaryArtist != cleanArtist)
              '$cleanTitle $primaryArtist'.trim(),
            '$cleanTitle $cleanArtist'.trim(),
            if (primaryArtist.isNotEmpty && primaryArtist != cleanArtist)
              '$cleanTitle $primaryArtist official audio'.trim(),
            '$cleanTitle $cleanArtist official audio'.trim(),
            cleanTitle,
          ];

    for (final query in queries) {
      try {
        final hit = await _fetchYouTubeQuery(
          query: query,
          title: title,
          artist: artist,
          duration: duration,
          maxCandidates: fastSearch ? 3 : 5,
          preferMusicSearch: fastSearch,
          preferredBitrateKbps: preferredBitrateKbps,
        );
        if (hit != null) return hit;
      } catch (_) {
        // try next query variant
      }
    }
    return null;
  }

  Future<_PreviewHit?> _fetchYouTubeQuery({
    required String query,
    required String title,
    required String artist,
    Duration? duration,
    int maxCandidates = 5,
    bool preferMusicSearch = false,
    int? preferredBitrateKbps,
  }) async {
    // YouTube Music search is not age-gated like the main YouTube search and
    // returns proper song matches ("XXXX (feat. Hev Abi)") for explicit tracks.
    // Fall back to the main YouTube search when it has no music result.
    var candidates = preferMusicSearch
        ? await _ytMusicSearch(query)
        : const <_YouTubeCandidate>[];
    final usedMusicSearch = candidates.isNotEmpty;
    if (candidates.isEmpty) {
      candidates = await _ytSearch(query);
    }
    if (candidates.isEmpty) return null;
    debugPrint(
      '[Enrich] ${usedMusicSearch ? 'ytm' : 'yt'} ${candidates.length} candidates: '
      '${candidates.take(3).map((c) => '${c.title} / ${c.channel}').join(' | ')}',
    );

    final wantTitle = _normalize(title);
    final wantArtist = _normalize(artist);
    final wantSeconds = duration?.inSeconds ?? 0;

    // Smart multi-artist matching tokens. Featured artists in the catalog
    // title count too: "Araw-Araw Love (feat. Flow G)" is often uploaded
    // under Flow G even when the artist field says "Luz".
    final artistTokens = _artistTokens(title, artist);

    final scored = <({_YouTubeCandidate c, int score})>[];
    var rejTitle = 0;
    var rejVersion = 0;
    var rejStudio = 0;
    var rejArtist = 0;
    for (final c in candidates) {
      if (c.videoId.isEmpty || c.title.isEmpty) continue;
      final hitTitle = _normalize(c.title);
      if (wantTitle.isEmpty) continue;

      // YouTube titles usually carry the artist as a prefix and words such as
      // "Official Audio" / "Lyrics" as a suffix. Comparing the raw strings
      // rejected perfectly valid uploads (e.g. "Hev Abi, Kristina Dawn -
      // Makasarili Malambing (Audio)" vs "Makasarili Malambing (feat. Hev
      // Abi)"), which made locating fall through every slow fallback.
      final titleMatch = _youtubeTitleMatch(
        wantTitle: title,
        wantArtist: artist,
        hitTitle: c.title,
        hitChannel: c.channel,
      );
      // Extra unrelated words in the title ("VENOM 3 THE LAST DANCE by Maroon
      // 5 Memories") point at a fan edit/remix, not the original upload; let
      // the next query (usually the bare title) find the exact song row.
      if (!titleMatch.exact) {
        rejTitle++;
        continue;
      }
      if (!versionCompatible(wantTitle, hitTitle)) {
        rejVersion++;
        continue;
      }

      final lowered = '${c.title} ${c.channel}'.toLowerCase();
      if (isNonStudioVariant(lowered, '$title $artist')) {
        rejStudio++;
        continue;
      }

      final hitChannel = _normalize(c.channel);
      final isOfficialUpload = _hasOfficialMarker(lowered);
      // Original artist's own channel (artist/VEVO/Topic) always passes. A
      // label channel is fine only when the title credits the artist AND marks
      // the upload official; covers/fan reuploads ("Sunday Morning - Maroon 5"
      // on someone else's channel) mention the artist in the title only.
      final channelHasArtist =
          wantArtist.isNotEmpty &&
          _artistMatches(
            wantArtist: wantArtist,
            artistTokens: artistTokens,
            hitTitle: '',
            hitChannel: hitChannel,
          );
      final titleCreditsArtist =
          wantArtist.isNotEmpty &&
          !channelHasArtist &&
          isOfficialUpload &&
          _artistMatches(
            wantArtist: wantArtist,
            artistTokens: artistTokens,
            hitTitle: hitTitle,
            hitChannel: '',
          );
      if (wantArtist.isNotEmpty && !channelHasArtist && !titleCreditsArtist) {
        rejArtist++;
        continue;
      }

      var score = titleMatch.exact ? 4 : 2;
      if (wantArtist.isNotEmpty) score += 3;
      if (channelHasArtist) score += 3;

      if (lowered.contains('official audio') ||
          lowered.contains('[audio]') ||
          lowered.contains('(audio)') ||
          lowered.contains('official lyric') ||
          lowered.contains('lyric video') ||
          c.channel.toLowerCase().endsWith('- topic')) {
        score += 4;
      } else if (lowered.contains('official music video') ||
          lowered.contains('official video') ||
          lowered.contains('music video')) {
        score -= 2;
      }

      if (wantSeconds > 35 && c.lengthSeconds > 0) {
        final diff = (c.lengthSeconds - wantSeconds).abs();
        if (diff <= 3) {
          score += 5;
        } else if (diff <= 8) {
          score += 3;
        } else if (diff <= 15) {
          score += 1;
        } else {
          score -= 3;
        }
      }

      scored.add((c: c, score: score));
    }
    if (scored.isEmpty) {
      debugPrint(
        '[Enrich] yt-nomatch n=${candidates.length} '
        'title=$rejTitle ver=$rejVersion studio=$rejStudio '
        'artist=$rejArtist query="$query"',
      );
      return null;
    }
    scored.sort((a, b) => b.score.compareTo(a.score));

    // Try the best candidates in order: progressive MP4 streams (itag 18)
    // are unthrottled and directly streamable by ExoPlayer/just_audio with
    // no range probe overhead or throttle cooldown risk.
    for (final entry in scored.take(maxCandidates)) {
      final stream = await _ytAudioStream(
        entry.c.videoId,
        preferredKbps: preferredBitrateKbps,
      );
      if (stream == null || stream.url.isEmpty) continue;
      if (stream.title.isNotEmpty &&
          !_isOriginalYouTubeMatch(
            title: title,
            artist: artist,
            hitTitle: stream.title,
            hitAuthor: stream.author,
          )) {
        debugPrint(
          '[Enrich] yt-stream ${entry.c.videoId} rejected '
          'title="${stream.title}" author="${stream.author}"',
        );
        continue;
      }
      if (!_durationMatches(stream.lengthSeconds, duration)) {
        debugPrint(
          '[Enrich] yt-duration ${entry.c.videoId} '
          '${stream.lengthSeconds}s vs ${duration?.inSeconds}s',
        );
        continue;
      }

      if (!stream.isProgressive &&
          !stream.isHls &&
          stream.url.contains('googlevideo.com')) {
        final bytes = await _probeAudioUrl(stream.url);
        if (bytes == null) continue;
      }

      return _PreviewHit(
        previewUrl: stream.url,
        artworkUrl: 'https://i.ytimg.com/vi/${entry.c.videoId}/hqdefault.jpg',
        duration: stream.lengthSeconds > 0
            ? Duration(seconds: stream.lengthSeconds)
            : null,
        isFullLength: true,
        isYouTube: true,
        youtubeVideoId: entry.c.videoId,
        isHls: stream.isHls,
      );
    }
    return null;
  }

  Future<List<_YouTubeCandidate>> _ytSearch(String query) async {
    final uri = Uri.https('www.youtube.com', '/youtubei/v1/search', {
      'key': _ytKey,
      'prettyPrint': 'false',
    });
    final body = jsonEncode({
      'context': {
        'client': {
          'clientName': 'ANDROID',
          'clientVersion': _ytClientVersion,
          'hl': 'en',
          'gl': 'US',
        },
      },
      'query': query,
    });

    final http.Response response;
    try {
      response = await _client
          .post(
            uri,
            headers: {
              'User-Agent': _browserUserAgent,
              'Content-Type': 'application/json',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 12));
    } catch (e) {
      debugPrint('[Enrich] yt-search error $e');
      return const [];
    }
    if (response.statusCode != 200) {
      debugPrint('[Enrich] yt-search status ${response.statusCode}');
      return const [];
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      return const [];
    }
    if (decoded is! Map<String, dynamic>) return const [];

    Object? sections = decoded['contents'];
    if (sections is Map<String, dynamic>) {
      sections = sections['sectionListRenderer'];
    } else {
      return const [];
    }
    if (sections is! Map<String, dynamic>) return const [];
    final sectionList = sections['contents'];
    if (sectionList is! List) return const [];

    final out = <_YouTubeCandidate>[];
    for (final section in sectionList) {
      if (section is! Map<String, dynamic>) continue;
      final itemSection = section['itemSectionRenderer'];
      if (itemSection is! Map<String, dynamic>) continue;
      final items = itemSection['contents'];
      if (items is! List) continue;
      for (final item in items) {
        if (item is! Map<String, dynamic>) continue;
        Map<String, dynamic>? vr;
        for (final key in [
          'compactVideoRenderer',
          'videoRenderer',
          'videoWithContextRenderer',
        ]) {
          final v = item[key];
          if (v is Map<String, dynamic>) {
            vr = v;
            break;
          }
        }
        if (vr == null) continue;
        final videoId = vr['videoId']?.toString() ?? '';
        if (videoId.isEmpty) continue;
        final title =
            _ytRunsText(vr['title']) ?? vr['headline']?.toString() ?? '';
        var channel = '';
        for (final key in ['ownerText', 'longBylineText', 'shortBylineText']) {
          final text = _ytRunsText(vr[key]);
          if (text != null && text.isNotEmpty) {
            channel = text;
            break;
          }
        }
        final lengthSeconds = _ytLengthSeconds(vr['lengthText']);
        if (title.trim().isEmpty || lengthSeconds <= 0) continue;
        out.add(
          _YouTubeCandidate(
            videoId: videoId,
            title: title.trim(),
            channel: channel.trim(),
            lengthSeconds: lengthSeconds,
          ),
        );
        if (out.length >= 12) return out;
      }
    }
    return out;
  }

  /// Search YouTube Music for proper song entries.
  ///
  /// The regular YouTube search returns an age-confirmation promo instead of
  /// results for explicit tracks, leaving songs such as "XXXX" and "Quickie"
  /// stuck on LOCATING. YouTube Music returns the actual song with a playable
  /// video id, and its results already carry clean title/artist metadata.
  Future<List<_YouTubeCandidate>> _ytMusicSearch(
    String query, {
    bool songsOnly = false,
    String? region,
  }) async {
    final uri = Uri.https('music.youtube.com', '/youtubei/v1/search', {
      'key': _ytKey,
      'prettyPrint': 'false',
    });
    final body = jsonEncode({
      'context': {
        'client': {
          'clientName': 'WEB_REMIX',
          'clientVersion': '1.20250101.01.00',
          'hl': 'en',
          'gl': region ?? (songsOnly ? 'PH' : 'US'),
        },
      },
      'query': query,
      // YouTube Music's "Songs" filter. Without it the query can surface
      // podcasts, meditations and audiobooks alongside music.
      if (songsOnly) 'params': 'EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D',
    });

    final http.Response response;
    try {
      response = await _client
          .post(
            uri,
            headers: {
              'User-Agent': _browserUserAgent,
              'Content-Type': 'application/json',
            },
            body: body,
          )
          .timeout(const Duration(seconds: 12));
    } catch (e) {
      debugPrint('[Enrich] ytm-search error $e');
      return const [];
    }
    if (response.statusCode != 200) {
      debugPrint('[Enrich] ytm-search status ${response.statusCode}');
      return const [];
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      return const [];
    }
    if (decoded is! Map<String, dynamic>) return const [];

    Object? contents = decoded['contents'];
    if (contents is Map<String, dynamic>) {
      final tabbed = contents['tabbedSearchResultsRenderer'];
      if (tabbed is Map<String, dynamic>) {
        final tabs = tabbed['tabs'];
        if (tabs is List && tabs.isNotEmpty) {
          final tab = tabs.first;
          if (tab is Map<String, dynamic>) {
            final tabRenderer = tab['tabRenderer'];
            if (tabRenderer is Map<String, dynamic>) {
              contents = tabRenderer['content'];
            }
          }
        }
      }
    }
    if (contents is! Map<String, dynamic>) return const [];
    final sectionListRenderer = contents['sectionListRenderer'];
    if (sectionListRenderer is! Map<String, dynamic>) return const [];
    final sectionList = sectionListRenderer['contents'];
    if (sectionList is! List) return const [];

    final out = <_YouTubeCandidate>[];
    for (final section in sectionList) {
      if (section is! Map<String, dynamic>) continue;
      // The Songs filter returns a musicShelfRenderer; unfiltered search
      // returns itemSectionRenderer entries.
      final sectionRenderer =
          section['musicShelfRenderer'] ?? section['itemSectionRenderer'];
      if (sectionRenderer is! Map<String, dynamic>) continue;
      final items = sectionRenderer['contents'];
      if (items is! List) continue;
      for (final item in items) {
        if (item is! Map<String, dynamic>) continue;
        final renderer = item['musicResponsiveListItemRenderer'];
        if (renderer is! Map<String, dynamic>) continue;

        var videoId = '';
        final playlistItem = renderer['playlistItemData'];
        if (playlistItem is Map<String, dynamic>) {
          videoId = playlistItem['videoId']?.toString() ?? '';
        }
        if (videoId.isEmpty) {
          final overlay = renderer['overlay'];
          if (overlay is Map<String, dynamic>) {
            final overlayRenderer =
                overlay['musicItemThumbnailOverlayRenderer'];
            if (overlayRenderer is Map<String, dynamic>) {
              final content = overlayRenderer['content'];
              if (content is Map<String, dynamic>) {
                final playButton = content['musicPlayButtonRenderer'];
                if (playButton is Map<String, dynamic>) {
                  final endpoint = playButton['playNavigationEndpoint'];
                  if (endpoint is Map<String, dynamic>) {
                    final watch = endpoint['watchEndpoint'];
                    if (watch is Map<String, dynamic>) {
                      videoId = watch['videoId']?.toString() ?? '';
                    }
                  }
                }
              }
            }
          }
        }
        if (videoId.isEmpty) continue;

        final flexColumns = renderer['flexColumns'];
        if (flexColumns is! List || flexColumns.isEmpty) continue;
        // second column shapes: "Song • Maroon 5" / "Maroon 5 • 5.5M views • 4:56".
        final firstColumn = flexColumns.first;
        if (firstColumn is! Map<String, dynamic>) continue;
        final firstRenderer =
            firstColumn['musicResponsiveListItemFlexColumnRenderer'];
        if (firstRenderer is! Map<String, dynamic>) continue;
        final title = _ytRunsText(firstRenderer['text']) ?? '';
        if (title.trim().isEmpty) continue;

        var channel = '';
        var lengthSeconds = 0;
        var itemType = '';
        if (flexColumns.length > 1) {
          final secondColumn = flexColumns[1];
          if (secondColumn is Map<String, dynamic>) {
            final secondRenderer =
                secondColumn['musicResponsiveListItemFlexColumnRenderer'];
            if (secondRenderer is Map<String, dynamic>) {
              final text = secondRenderer['text'];
              if (text is Map<String, dynamic>) {
                final runs = text['runs'];
                if (runs is List) {
                  final parts = <String>[];
                  for (final run in runs) {
                    if (run is Map<String, dynamic>) {
                      final value = run['text']?.toString().trim() ?? '';
                      if (value.isNotEmpty && value != '•') parts.add(value);
                    }
                  }
                  // "Song • Loonie • 23M plays" or
                  // "Maroon 5 • 5.5M views • 4:56": the channel is the first
                  // part that is not a type label, a count or a duration.
                  const itemTypes = {
                    'song',
                    'video',
                    'album',
                    'single',
                    'ep',
                    'playlist',
                    'artist',
                    'episode',
                    'podcast',
                    'audiobook',
                    'profile',
                  };
                  final durationPattern = RegExp(r'^\d+(?::\d+)+$');
                  for (final part in parts) {
                    final lower = part.toLowerCase();
                    if (durationPattern.hasMatch(lower)) {
                      lengthSeconds = _ytLengthSeconds(part);
                      continue;
                    }
                    if (channel.isNotEmpty) continue;
                    if (itemTypes.contains(lower)) {
                      itemType = lower;
                      continue;
                    }
                    if (lower.endsWith(' plays') ||
                        lower.endsWith(' views') ||
                        lower.endsWith(' subscribers') ||
                        lower.endsWith(' monthly audience')) {
                      continue;
                    }
                    channel = part;
                  }
                }
              }
            }
          }
        }
        // Only real music entries when the caller asked for songs; album,
        // playlist, podcast, episode and audiobook rows are not playable songs.
        if (songsOnly &&
            itemType.isNotEmpty &&
            itemType != 'song' &&
            itemType != 'video') {
          continue;
        }

        out.add(
          _YouTubeCandidate(
            videoId: videoId,
            title: title.trim(),
            channel: channel,
            lengthSeconds: lengthSeconds,
          ),
        );
        if (out.length >= 12) return out;
      }
    }
    return out;
  }

  Future<_YouTubeStream?> _ytAudioStream(
    String videoId, {
    int? preferredKbps,
  }) async {
    // VISIONOS returns the full-length HLS manifest; direct googlevideo
    // adaptive URLs cut off after ~1 MB. It needs an ANDROID-issued
    // visitorData, so once cached it is tried first in a single request.
    final cachedVisitor = _ytVisitorData;
    if (cachedVisitor != null && cachedVisitor.isNotEmpty) {
      final vision = await _ytVisionOsPlayer(videoId, cachedVisitor);
      if (vision != null && _ytPlayable(vision, videoId, noteBlocked: false)) {
        final stream = _ytVisionOsStream(videoId, vision);
        if (stream != null) return stream;
      }
    }

    if (youtubeCoolingDown) {
      debugPrint('[Enrich] yt-player $videoId skipped cooling');
      return null;
    }

    final android = await _ytAndroidPlayer(videoId);
    final androidPlayable = android != null && _ytPlayable(android, videoId);
    // The ANDROID response can carry a fresh visitorData even when its own
    // playability is LOGIN_REQUIRED; VISIONOS can still resolve with it.
    final visitor = _ytVisitorData;
    if (visitor != null && visitor.isNotEmpty && visitor != cachedVisitor) {
      final vision = await _ytVisionOsPlayer(videoId, visitor);
      if (vision != null && _ytPlayable(vision, videoId, noteBlocked: false)) {
        final stream = _ytVisionOsStream(videoId, vision);
        if (stream != null) return stream;
      }
    }
    if (!androidPlayable) return null;

    return _parseYouTubeStreams(videoId, android, preferredKbps: preferredKbps);
  }

  Future<Map<String, dynamic>?> _ytPlayerPost({
    required Map<String, dynamic> body,
    required Map<String, String> headers,
    bool noteBlocked = true,
  }) async {
    final uri = Uri.https('www.youtube.com', '/youtubei/v1/player', {
      'key': _ytKey,
      'prettyPrint': 'false',
    });
    final http.Response response;
    try {
      response = await _client
          .post(uri, headers: headers, body: jsonEncode(body))
          .timeout(const Duration(seconds: 12));
    } catch (e) {
      debugPrint('[Enrich] yt-player error $e');
      return null;
    }
    if (response.statusCode != 200) {
      debugPrint('[Enrich] yt-player status ${response.statusCode}');
      if (noteBlocked &&
          (response.statusCode == 429 || response.statusCode == 503)) {
        _noteYouTubeBlocked();
      }
      return null;
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      debugPrint('[Enrich] yt-player bad json');
      return null;
    }
    if (decoded is! Map<String, dynamic>) return null;
    final context = decoded['responseContext'];
    if (context is Map<String, dynamic>) {
      final visitor = context['visitorData'];
      if (visitor is String && visitor.isNotEmpty) {
        _ytVisitorData = visitor;
      }
    }
    return decoded;
  }

  Future<Map<String, dynamic>?> _ytAndroidPlayer(String videoId) {
    return _ytPlayerPost(
      body: {
        'context': {
          'client': {
            'clientName': 'ANDROID',
            'clientVersion': _ytClientVersion,
            'hl': 'en',
            'gl': 'US',
          },
        },
        'videoId': videoId,
        'contentCheckOk': true,
        'racyCheckOk': true,
      },
      headers: {
        // The ANDROID innertube client expects the matching Android
        // app UA. Sending a desktop browser UA with it is a client/UA
        // mismatch, and YouTube answers that combination with "Sign in
        // to confirm you're not a bot" (LOGIN_REQUIRED) on many mobile
        // carrier IPs.
        'User-Agent': ytAndroidUserAgent,
        'Content-Type': 'application/json',
        'X-YouTube-Client-Name': '3',
        'X-YouTube-Client-Version': _ytClientVersion,
      },
    );
  }

  Future<Map<String, dynamic>?> _ytVisionOsPlayer(
    String videoId,
    String visitorData,
  ) {
    return _ytPlayerPost(
      body: {
        'context': {
          'client': {
            'clientName': 'VISIONOS',
            'clientVersion': _ytVisionOsClientVersion,
            'deviceMake': 'Apple',
            'deviceModel': 'RealityDevice17,1',
            'userAgent': _ytVisionOsUserAgent,
            'osName': 'visionOS',
            'osVersion': '26.5.23O471',
            'hl': 'en',
            'gl': 'US',
            'visitorData': visitorData,
          },
        },
        'videoId': videoId,
        'contentCheckOk': true,
        'racyCheckOk': true,
      },
      headers: {
        'User-Agent': _ytVisionOsUserAgent,
        'Content-Type': 'application/json',
        'X-YouTube-Client-Name': '101',
        'X-YouTube-Client-Version': _ytVisionOsClientVersion,
        'X-Goog-Visitor-Id': visitorData,
      },
      noteBlocked: false,
    );
  }

  bool _ytPlayable(
    Map<String, dynamic> decoded,
    String videoId, {
    bool noteBlocked = true,
  }) {
    final playability = decoded['playabilityStatus'];
    if (playability is Map<String, dynamic>) {
      final status = playability['status']?.toString();
      if (status != 'OK') {
        final reason = playability['reason']?.toString() ?? '';
        debugPrint(
          '[Enrich] yt-player $videoId playability '
          '$status reason=$reason',
        );
        if (noteBlocked &&
            (status == 'LOGIN_REQUIRED' ||
                reason.toLowerCase().contains('not a bot'))) {
          _noteYouTubeBlocked();
        }
        return false;
      }
    }
    // Only the ANDROID player clears the bot-check cooldown on success;
    // VISIONOS succeeding must not re-open ANDROID requests while blocked.
    if (noteBlocked) _ytPlayerCoolDownUntil = null;
    return true;
  }

  _YouTubeStream? _ytVisionOsStream(
    String videoId,
    Map<String, dynamic> decoded,
  ) {
    final streamingData = decoded['streamingData'];
    if (streamingData is! Map<String, dynamic>) return null;
    final hls = streamingData['hlsManifestUrl']?.toString() ?? '';
    if (hls.isEmpty) {
      debugPrint('[Enrich] yt-visionos $videoId no hls manifest');
      return null;
    }
    final details = _ytVideoDetails(decoded);
    return _YouTubeStream(
      url: hls,
      lengthSeconds: details.lengthSeconds,
      title: details.title,
      author: details.author,
      isHls: true,
    );
  }

  static ({String title, String author, int lengthSeconds}) _ytVideoDetails(
    Map<String, dynamic> decoded,
  ) {
    var title = '';
    var author = '';
    var lengthSeconds = 0;
    final details = decoded['videoDetails'];
    if (details is Map<String, dynamic>) {
      title = details['title']?.toString() ?? '';
      author = details['author']?.toString() ?? '';
      final raw = details['lengthSeconds'];
      lengthSeconds = raw is int
          ? raw
          : int.tryParse(raw?.toString() ?? '') ?? 0;
    }
    return (title: title, author: author, lengthSeconds: lengthSeconds);
  }

  _YouTubeStream? _parseYouTubeStreams(
    String videoId,
    Map<String, dynamic> decoded, {
    int? preferredKbps,
  }) {
    final streamingData = decoded['streamingData'];
    if (streamingData is! Map<String, dynamic>) {
      debugPrint('[Enrich] yt-player $videoId no streamingData');
      return null;
    }
    final details = _ytVideoDetails(decoded);
    final videoTitle = details.title;
    final videoAuthor = details.author;
    final videoLengthSeconds = details.lengthSeconds;
    // 1. Check progressive formats first (e.g. itag 18: 360p MP4 container with unthrottled AAC audio).
    // Progressive MP4 streams contain AAC audio and are NOT rate-limited by YouTube's SABR
    // algorithm, preventing 403 Forbidden errors and playback stalls. ExoPlayer decodes audio
    // natively from progressive MP4 containers.
    //
    // They carry roughly 96-160 kbps, so they remain the safe default for
    // Automatic / Normal / High. Low and Very High fall through to adaptive
    // formats, where the closest advertised bitrate can actually be chosen.
    final stereoProgressive =
        preferredKbps == null || (preferredKbps >= 96 && preferredKbps <= 192);
    final progFormats = streamingData['formats'];
    if (stereoProgressive && progFormats is List) {
      for (final f in progFormats) {
        if (f is! Map<String, dynamic>) continue;
        final url = f['url']?.toString() ?? '';
        if (url.isEmpty) continue;
        final mime = f['mimeType']?.toString() ?? '';
        final itag = f['itag'];
        final hasAudio =
            mime.contains('mp4a') ||
            f.containsKey('audioSampleRate') ||
            f.containsKey('audioQuality');
        if (itag == 18 || (mime.startsWith('video/mp4') && hasAudio)) {
          return _YouTubeStream(
            url: url,
            lengthSeconds: videoLengthSeconds,
            isProgressive: true,
            title: videoTitle,
            author: videoAuthor,
          );
        }
      }
    }

    // 2. Fallback to adaptive audio formats if progressive formats are missing:
    final formats = streamingData['adaptiveFormats'];
    if (formats is! List) {
      debugPrint('[Enrich] yt-player $videoId no formats');
      return null;
    }

    String bestUrl = '';
    var bestBitrate = -1;
    var fallbackUrl = '';
    var fallbackBitrate = -1;
    var closestMp4Url = '';
    var closestMp4Diff = 1 << 30;
    var closestMp4Bitrate = -1;
    var closestAnyUrl = '';
    var closestAnyDiff = 1 << 30;
    var closestAnyBitrate = -1;
    final targetBitrate = (preferredKbps ?? 0) * 1000;

    for (final f in formats) {
      if (f is! Map<String, dynamic>) continue;
      final mime = f['mimeType']?.toString() ?? '';
      if (!mime.startsWith('audio/')) continue;
      final url = f['url']?.toString() ?? '';
      if (url.isEmpty) continue;
      final bitrate = f['bitrate'] is int
          ? f['bitrate'] as int
          : int.tryParse(f['bitrate']?.toString() ?? '') ?? 0;
      final diff = (bitrate - targetBitrate).abs();
      if (mime.startsWith('audio/mp4')) {
        if (bitrate > bestBitrate) {
          bestBitrate = bitrate;
          bestUrl = url;
        }
        if (preferredKbps != null &&
            (diff < closestMp4Diff ||
                (diff == closestMp4Diff && bitrate > closestMp4Bitrate))) {
          closestMp4Diff = diff;
          closestMp4Bitrate = bitrate;
          closestMp4Url = url;
        }
      } else {
        if (bitrate > fallbackBitrate) {
          fallbackBitrate = bitrate;
          fallbackUrl = url;
        }
        if (preferredKbps != null &&
            (diff < closestAnyDiff ||
                (diff == closestAnyDiff && bitrate > closestAnyBitrate))) {
          closestAnyDiff = diff;
          closestAnyBitrate = bitrate;
          closestAnyUrl = url;
        }
      }
    }
    final url = preferredKbps == null
        ? (bestUrl.isNotEmpty ? bestUrl : fallbackUrl)
        : (closestMp4Url.isNotEmpty
              ? closestMp4Url
              : (closestAnyUrl.isNotEmpty
                    ? closestAnyUrl
                    : (bestUrl.isNotEmpty ? bestUrl : fallbackUrl)));
    if (url.isEmpty) return null;

    return _YouTubeStream(
      url: url,
      lengthSeconds: videoLengthSeconds,
      isProgressive: false,
      title: videoTitle,
      author: videoAuthor,
    );
  }

  static String? _ytRunsText(Object? value) {
    if (value is String) return value;
    if (value is! Map<String, dynamic>) return null;
    final simple = value['simpleText'];
    if (simple is String && simple.isNotEmpty) return simple;
    final accessibility = value['accessibility'];
    if (accessibility is Map<String, dynamic>) {
      final label = accessibility['accessibilityData'];
      if (label is Map<String, dynamic>) {
        final text = label['label'];
        if (text is String && text.isNotEmpty) return text;
      }
    }
    final runs = value['runs'];
    if (runs is! List || runs.isEmpty) return null;
    final text = runs
        .whereType<Map<String, dynamic>>()
        .map((r) => r['text']?.toString() ?? '')
        .join();
    return text.isEmpty ? null : text;
  }

  static int _ytLengthSeconds(Object? value) {
    String? raw;
    if (value is String) {
      raw = value;
    } else if (value is Map<String, dynamic>) {
      final simple = value['simpleText'];
      if (simple is String && simple.trim().isNotEmpty) {
        raw = simple;
      } else {
        final runs = value['runs'];
        if (runs is List) {
          final buffer = StringBuffer();
          for (final run in runs) {
            if (run is Map<String, dynamic>) {
              final text = run['text'];
              if (text is String) buffer.write(text);
            }
          }
          if (buffer.isNotEmpty) raw = buffer.toString();
        }
      }
      if (raw == null || raw.trim().isEmpty) {
        raw = _ytAccessibilityDurationLabel(value['accessibility']);
      }
    }
    if (raw == null || raw.trim().isEmpty) return 0;
    final trimmed = raw.trim();
    if (trimmed.contains(':')) {
      final parts = trimmed.split(':');
      var total = 0;
      for (final part in parts) {
        final n = int.tryParse(part.trim());
        if (n == null) return 0;
        total = total * 60 + n;
      }
      return total;
    }
    return _ytSpokenDurationSeconds(trimmed);
  }

  static String? _ytAccessibilityDurationLabel(Object? accessibility) {
    if (accessibility is! Map<String, dynamic>) return null;
    final data = accessibility['accessibilityData'];
    if (data is! Map<String, dynamic>) return null;
    final label = data['label'];
    return label is String && label.trim().isNotEmpty ? label : null;
  }

  static int _ytSpokenDurationSeconds(String label) {
    var total = 0;
    var matched = false;
    final hour = RegExp(r'(\d+)\s*hours?', caseSensitive: false);
    final minute = RegExp(r'(\d+)\s*minutes?', caseSensitive: false);
    final second = RegExp(r'(\d+)\s*seconds?', caseSensitive: false);
    final h = hour.firstMatch(label);
    if (h != null) {
      total += int.parse(h.group(1)!) * 3600;
      matched = true;
    }
    final m = minute.firstMatch(label);
    if (m != null) {
      total += int.parse(m.group(1)!) * 60;
      matched = true;
    }
    final s = second.firstMatch(label);
    if (s != null) {
      total += int.parse(s.group(1)!);
      matched = true;
    }
    return matched ? total : 0;
  }

  Future<_PreviewHit?> _fetchITunesPreview({
    required String title,
    required String artist,
  }) async {
    final query = '${_cleanQuery(title)} ${_cleanQuery(artist)}'.trim();
    if (query.isEmpty) return null;

    final uri = Uri.https('itunes.apple.com', '/search', {
      'term': query,
      'media': 'music',
      'entity': 'song',
      'limit': '8',
    });

    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 12));
    } catch (_) {
      return null;
    }
    if (response.statusCode != 200) return null;

    final Map<String, dynamic> decoded;
    try {
      decoded =
          jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true))
              as Map<String, dynamic>;
    } catch (_) {
      return null;
    }

    final results = decoded['results'];
    if (results is! List || results.isEmpty) return null;

    final wantTitle = _normalize(title);
    final wantArtist = _normalize(artist);

    _PreviewHit? fallback;
    var bestScore = -1;
    _PreviewHit? best;

    for (final item in results) {
      if (item is! Map<String, dynamic>) continue;
      final previewUrl = item['previewUrl'];
      if (previewUrl is! String || previewUrl.isEmpty) continue;

      final hitTitle = _normalize(item['trackName']?.toString() ?? '');
      final hitArtist = _normalize(item['artistName']?.toString() ?? '');
      if (hitTitle.isEmpty) continue;
      if (!versionCompatible(wantTitle, hitTitle)) continue;

      final rawTitle = (item['trackName']?.toString() ?? '').toLowerCase();
      final rawArtist = (item['artistName']?.toString() ?? '').toLowerCase();
      final combined = '$rawTitle $rawArtist';

      if (isNonStudioVariant(combined, '$title $artist')) continue;

      if (wantArtist.isNotEmpty) {
        final artistMatches =
            hitArtist == wantArtist ||
            hitArtist.contains(wantArtist) ||
            wantArtist.contains(hitArtist);
        if (!artistMatches) continue;
      }

      final hit = _PreviewHit(
        previewUrl: previewUrl,
        artworkUrl: _hiResArtwork(item['artworkUrl100']),
        duration: _durationFromMs(item['trackTimeMillis']),
      );

      fallback ??= hit;

      var score = 0;
      if (hitTitle == wantTitle) {
        score += 4;
      } else if (wantTitle.isNotEmpty &&
          (hitTitle.contains(wantTitle) || wantTitle.contains(hitTitle))) {
        score += 2;
      } else {
        continue;
      }
      if (wantArtist.isNotEmpty) {
        score += 3;
      }
      final kind = (item['kind']?.toString() ?? '').toLowerCase();
      if (kind == 'song') score += 1;

      if (score > bestScore) {
        bestScore = score;
        best = hit;
      }
    }

    return best ?? fallback;
  }

  Future<_PreviewHit?> _fetchDeezerPreview({
    required String title,
    required String artist,
  }) async {
    final query = '${_cleanQuery(title)} ${_cleanQuery(artist)}'.trim();
    if (query.isEmpty) return null;

    final uri = Uri.https('api.deezer.com', '/search', {'q': query});

    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 12));
    } catch (_) {
      return null;
    }
    if (response.statusCode != 200) return null;

    final Map<String, dynamic> decoded;
    try {
      decoded =
          jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true))
              as Map<String, dynamic>;
    } catch (_) {
      return null;
    }

    final results = decoded['data'];
    if (results is! List || results.isEmpty) return null;

    final wantTitle = _normalize(title);
    final wantArtist = _normalize(artist);

    var bestScore = -1;
    _PreviewHit? best;

    for (final item in results) {
      if (item is! Map<String, dynamic>) continue;
      final previewUrl = item['preview'];
      if (previewUrl is! String || previewUrl.isEmpty) continue;

      final hitTitle = _normalize(item['title']?.toString() ?? '');
      Object? artistObj = item['artist'];
      final hitArtist = _normalize(
        artistObj is Map ? (artistObj['name']?.toString() ?? '') : '',
      );
      if (hitTitle.isEmpty) continue;
      if (!versionCompatible(wantTitle, hitTitle)) continue;

      final rawTitle = (item['title']?.toString() ?? '').toLowerCase();
      final rawArtist =
          (artistObj is Map ? (artistObj['name']?.toString() ?? '') : '')
              .toLowerCase();
      final combined = '$rawTitle $rawArtist';

      if (isNonStudioVariant(combined, '$title $artist')) continue;

      if (wantArtist.isNotEmpty) {
        final artistMatches =
            hitArtist == wantArtist ||
            hitArtist.contains(wantArtist) ||
            wantArtist.contains(hitArtist);
        if (!artistMatches) continue;
      }

      String? artwork;
      final album = item['album'];
      if (album is Map) {
        final xl = album['cover_xl'] ?? album['cover_big'] ?? album['cover'];
        if (xl is String && xl.isNotEmpty) artwork = xl;
      }

      final hit = _PreviewHit(previewUrl: previewUrl, artworkUrl: artwork);

      var score = 0;
      if (hitTitle == wantTitle) {
        score += 4;
      } else if (wantTitle.isNotEmpty &&
          (hitTitle.contains(wantTitle) || wantTitle.contains(hitTitle))) {
        score += 2;
      } else {
        continue;
      }
      if (wantArtist.isNotEmpty) {
        score += 3;
      }
      if (score > bestScore) {
        bestScore = score;
        best = hit;
      }
    }

    return best;
  }

  static String? _scCachedClientId;
  static DateTime? _scClientIdExpiry;
  static Future<String?>? _scClientIdInFlight;

  /// SoundCloud exposes its API client in the page hydration payload:
  /// `{"hydratable":"apiClient","data":{"id":"...","isExpiring":true}}`.
  /// Reading it from the 80 KB HTML is far faster (and more reliable on
  /// mobile data) than downloading the multi-megabyte JS bundles.
  static final RegExp _scHydrationClientIdPattern = RegExp(
    '"hydratable"\\s*:\\s*"apiClient"\\s*,\\s*"data"\\s*:\\s*\\{[^}]*'
    '"id"\\s*:\\s*"([a-zA-Z0-9_-]{20,})"',
  );

  static final RegExp _scScriptClientIdPattern = RegExp(
    "(?:client_id|clientId)\\s*[:=]\\s*[\"']([a-zA-Z0-9_-]{20,})[\"']",
  );

  void _invalidateSoundCloudClientId() {
    _scCachedClientId = null;
    _scClientIdExpiry = null;
  }

  Future<String?> _getSoundCloudClientId({bool forceRefresh = false}) {
    if (!forceRefresh &&
        _scCachedClientId != null &&
        _scClientIdExpiry != null &&
        DateTime.now().isBefore(_scClientIdExpiry!)) {
      return Future<String?>.value(_scCachedClientId);
    }
    final inFlight = _scClientIdInFlight;
    if (inFlight != null) return inFlight;
    final future = _fetchSoundCloudClientId().whenComplete(() {
      _scClientIdInFlight = null;
    });
    _scClientIdInFlight = future;
    return future;
  }

  Future<String?> _fetchSoundCloudClientId() async {
    try {
      final homeRes = await _client
          .get(
            Uri.parse('https://soundcloud.com'),
            headers: {'User-Agent': _browserUserAgent},
          )
          .timeout(const Duration(seconds: 10));

      if (homeRes.statusCode == 200) {
        final html = utf8.decode(homeRes.bodyBytes, allowMalformed: true);

        final hydrated = _scHydrationClientIdPattern.firstMatch(html);
        if (hydrated != null) {
          _scCachedClientId = hydrated.group(1);
          _scClientIdExpiry = DateTime.now().add(const Duration(hours: 6));
          return _scCachedClientId;
        }

        // Older layouts only carry the id in the JS bundles. Fetch the most
        // likely candidates in parallel instead of one slow sequential pass.
        final scriptUrls = RegExp(r'<script[^>]+src="([^">]+\.js)"')
            .allMatches(html)
            .map((m) => m.group(1)!)
            .where((u) => u.contains('sndcdn.com'))
            .toList()
            .reversed
            .take(3)
            .toList();
        for (final sUrl in scriptUrls) {
          try {
            final uri = Uri.parse(
              sUrl.startsWith('http') ? sUrl : 'https://soundcloud.com$sUrl',
            );
            final jsRes = await _client
                .get(uri, headers: {'User-Agent': _browserUserAgent})
                .timeout(const Duration(seconds: 12));
            if (jsRes.statusCode != 200) continue;
            final match = _scScriptClientIdPattern.firstMatch(
              utf8.decode(jsRes.bodyBytes, allowMalformed: true),
            );
            if (match != null) {
              _scCachedClientId = match.group(1);
              _scClientIdExpiry = DateTime.now().add(const Duration(hours: 6));
              return _scCachedClientId;
            }
          } catch (_) {}
        }
      }
    } catch (_) {}

    // Never fall back to a hard-coded id: SoundCloud rotates them and a stale
    // id makes every lookup 401 forever.
    return null;
  }

  Future<_PreviewHit?> _fetchSoundCloudFullAudio({
    required String title,
    required String artist,
    Duration? duration,
  }) async {
    final cleanTitle = _cleanQuery(title);
    final cleanArtist = _cleanQuery(artist);
    if (cleanTitle.isEmpty) return null;

    var clientId = await _getSoundCloudClientId();
    if (clientId == null || clientId.isEmpty) return null;

    final primaryArtist = cleanArtist.split(_artistSplit).first.trim();
    final queries = <String>[
      '$cleanTitle $cleanArtist'.trim(),
      if (primaryArtist.isNotEmpty && primaryArtist != cleanArtist)
        '$cleanTitle $primaryArtist'.trim(),
      cleanTitle,
    ];

    final wantTitle = _normalize(title);
    final wantArtist = _normalize(artist);
    final wantBase = _normalize(_stripVersionQualifiers(_stripFeatured(title)));
    final artistTokens = _artistTokens(title, artist);
    final wantSec = duration?.inSeconds ?? 0;

    for (final q in queries) {
      try {
        Uri searchUri(String cid) => Uri.parse(
          'https://api-v2.soundcloud.com/search/tracks?q=${Uri.encodeComponent(q)}&client_id=$cid&limit=8',
        );
        final searchHeaders = {
          'User-Agent': _browserUserAgent,
          'Accept': 'application/json',
        };
        var res = await _client
            .get(searchUri(clientId!), headers: searchHeaders)
            .timeout(const Duration(seconds: 8));
        if (res.statusCode == 401 || res.statusCode == 403) {
          // The API client expired or rotated: refresh once and retry.
          _invalidateSoundCloudClientId();
          final refreshed = await _getSoundCloudClientId(forceRefresh: true);
          if (refreshed == null || refreshed.isEmpty) return null;
          clientId = refreshed;
          res = await _client
              .get(searchUri(clientId), headers: searchHeaders)
              .timeout(const Duration(seconds: 8));
        }
        if (res.statusCode != 200) continue;

        final Object? decoded;
        try {
          // Some SoundCloud responses omit charset and send Latin-1 names;
          // decoding UTF-8 lenient leaves U+FFFD and breaks artist matching.
          final utf8Body = utf8.decode(res.bodyBytes, allowMalformed: true);
          final body = utf8Body.contains('\uFFFD')
              ? latin1.decode(res.bodyBytes, allowInvalid: true)
              : utf8Body;
          decoded = jsonDecode(body);
        } catch (_) {
          continue;
        }
        if (decoded is! Map<String, dynamic>) continue;
        final collection = decoded['collection'] as List?;
        if (collection == null || collection.isEmpty) continue;

        var bestScore = -1;
        _PreviewHit? bestHit;

        for (final item in collection) {
          if (item is! Map<String, dynamic>) continue;
          final durMs = (item['duration'] as int?) ?? 0;
          final durSec = durMs ~/ 1000;
          if (durSec <= 0) continue;

          // If expected song length is > 60s, skip short previews < 35s or snipped tracks
          final isSnipped =
              item['snipped'] == true ||
              item['policy'] == 'SNIP' ||
              (wantSec > 60 && durSec < 35);
          if (isSnipped) continue;

          final rawTitle = item['title']?.toString() ?? '';
          final hitTitle = _normalize(rawTitle);
          if (hitTitle.isEmpty) continue;
          final hitBase = _normalize(
            _stripVersionQualifiers(_stripFeatured(rawTitle)),
          );
          final titleExact = hitBase == wantBase;
          final titleOverlaps =
              titleExact ||
              hitBase.contains(wantBase) ||
              wantBase.contains(hitBase);
          if (!titleOverlaps) continue;
          if (!versionCompatible(wantTitle, hitTitle)) continue;
          if (!_durationMatches(durSec, duration)) continue;

          final user = item['user'];
          final rawUser = user is Map
              ? (user['username']?.toString() ?? '')
              : '';
          final uName = _normalize(rawUser);
          final permalink = item['permalink_url']?.toString() ?? '';
          final userPermalink = user is Map
              ? (user['permalink_url']?.toString() ?? '')
              : '';
          final genre = item['genre']?.toString() ?? '';
          if (isNonStudioVariant(
            '$rawTitle $rawUser $permalink $userPermalink $genre',
            '$title $artist',
          )) {
            continue;
          }
          // SoundCloud's full-length results are mostly user re-uploads and
          // same-title covers ("Memories | Maroon 5" by a cover account).
          // Only the artist's own account is the original recording; a
          // title that merely names the artist is what covers look like.
          final compactUser = uName.replaceAll(' ', '');
          final uploaderMatches =
              wantArtist.isNotEmpty &&
              [wantArtist, ...artistTokens].any((tok) {
                final compactTok = tok.replaceAll(' ', '');
                return compactTok.length >= 2 && compactUser == compactTok;
              });
          if (wantArtist.isNotEmpty && !uploaderMatches) continue;

          var score = titleExact ? 5 : 2;
          if (wantArtist.isNotEmpty) score += 4;

          if (wantSec > 60) {
            final diff = (durSec - wantSec).abs();
            if (diff <= 10) {
              score += 6;
            } else if (diff <= 30) {
              score += 3;
            }
          }

          if (score > bestScore) {
            final transcodings = item['media']?['transcodings'] as List?;
            if (transcodings == null || transcodings.isEmpty) continue;

            String? streamUrl;
            var streamIsHls = false;
            for (final t in transcodings) {
              if (t is! Map<String, dynamic>) continue;
              final format = t['format'];
              final protocol =
                  (format is Map ? format['protocol']?.toString() : null)
                      ?.toLowerCase() ??
                  '';
              final mime =
                  (format is Map ? format['mime_type']?.toString() : null)
                      ?.toLowerCase() ??
                  '';
              final infoUrl = t['url']?.toString();
              if (infoUrl == null || infoUrl.isEmpty) continue;

              final isHls = protocol == 'hls' || infoUrl.contains('/hls');
              // Full-length SoundCloud tracks are HLS-only; the progressive
              // URL only exists for 30-second snippets (already filtered out
              // above). Only the fragmented-MP4 variant is usable: the legacy
              // `audio/mpegurl` preset resolves to 404.
              if (isHls && !mime.contains('mp4')) continue;
              if (!isHls &&
                  protocol.isNotEmpty &&
                  protocol != 'progressive' &&
                  !infoUrl.contains('/progressive')) {
                continue;
              }

              try {
                final resolveRes = await _client
                    .get(
                      Uri.parse('$infoUrl?client_id=$clientId'),
                      headers: {'User-Agent': _browserUserAgent},
                    )
                    .timeout(const Duration(seconds: 5));
                if (resolveRes.statusCode == 200) {
                  final Object? sDecoded;
                  try {
                    sDecoded = jsonDecode(
                      utf8.decode(resolveRes.bodyBytes, allowMalformed: true),
                    );
                  } catch (_) {
                    continue;
                  }
                  if (sDecoded is Map<String, dynamic>) {
                    final mediaUrl = sDecoded['url']?.toString();
                    if (mediaUrl == null || mediaUrl.isEmpty) continue;
                    final lowerMedia = mediaUrl.toLowerCase();
                    if (isHls) {
                      streamUrl = mediaUrl;
                      streamIsHls = true;
                      break;
                    }
                    if (!lowerMedia.contains('.m3u8') &&
                        !lowerMedia.contains('/hls')) {
                      streamUrl = mediaUrl;
                      streamIsHls = false;
                      break;
                    }
                  }
                }
              } catch (_) {}
            }

            if (streamUrl != null && streamUrl.isNotEmpty) {
              bestScore = score;
              final artwork = item['artwork_url']?.toString().replaceAll(
                'large.jpg',
                't500x500.jpg',
              );
              bestHit = _PreviewHit(
                previewUrl: streamUrl,
                artworkUrl: artwork,
                duration: Duration(seconds: durSec),
                isFullLength: true,
                isHls: streamIsHls,
              );
            }
          }
        }

        if (bestHit != null) return bestHit;
      } catch (_) {}
    }
    return null;
  }

  /// Full-length hunt: the archive catalog and YouTube race concurrently
  /// (archive URLs are permanent, so an archive hit wins); DuckDuckGo
  /// direct-audio follows. Each leg is capped: without caps, a slow
  /// network burns minutes across sequential timeouts (seen live: 165s).
  Future<_PreviewHit?> _fetchWebFullAudio({
    required String title,
    required String artist,
    Duration? duration,
    int? preferredBitrateKbps,
  }) async {
    try {
      final results = await Future.wait([
        _fetchArchiveOrgFullAudio(
          title: title,
          artist: artist,
          duration: duration,
        ).timeout(const Duration(seconds: 15)),
        _fetchYouTubeFullAudio(
          title: title,
          artist: artist,
          duration: duration,
          preferredBitrateKbps: preferredBitrateKbps,
        ).timeout(const Duration(seconds: 20)),
      ]);
      final archive = results[0];
      if (archive != null) {
        debugPrint(
          '[Enrich] webyt archive HIT ${Uri.tryParse(archive.previewUrl)?.host}',
        );
        return archive;
      }
      final yt = results[1];
      if (yt != null) {
        debugPrint('[Enrich] webyt youtube HIT');
        return yt;
      }
      debugPrint('[Enrich] webyt miss');
    } catch (e) {
      debugPrint('[Enrich] webyt error $e');
    }
    try {
      return await _fetchSearchEngineFullAudio(
        title: title,
        artist: artist,
        wantSeconds: duration?.inSeconds ?? 0,
      ).timeout(const Duration(seconds: 25));
    } catch (_) {
      return null;
    }
  }

  static const _minPlausibleFullTrackBytes = 900000;

  Future<_PreviewHit?> _fetchArchiveOrgFullAudio({
    required String title,
    required String artist,
    Duration? duration,
  }) async {
    final cleanTitle = _cleanQuery(title);
    if (cleanTitle.isEmpty) return null;
    final coolDown = _archiveCoolDownUntil;
    if (coolDown != null && DateTime.now().isBefore(coolDown)) return null;
    final cleanArtist = _cleanQuery(artist);

    final wantTitle = _normalize(title);
    final wantArtist = _normalize(artist);
    final wantSeconds = duration?.inSeconds ?? 0;

    final queries = <String>[
      if (cleanArtist.isNotEmpty)
        'title:("$cleanTitle") AND creator:("$cleanArtist")',
      'title:("$cleanTitle")',
      if (cleanArtist.isNotEmpty) '"$cleanTitle" AND "$cleanArtist"',
      if (cleanArtist.isNotEmpty) '$cleanArtist $cleanTitle',
      '"$cleanTitle"',
    ];

    final seen = <String>{};
    for (final query in queries) {
      final identifiers = await _archiveSearch(query);
      for (final identifier in identifiers) {
        if (!seen.add(identifier)) continue;
        final hit = await _archiveItemAudio(
          identifier: identifier,
          wantTitle: wantTitle,
          wantArtist: wantArtist,
          wantSeconds: wantSeconds,
        );
        if (hit != null) return hit;
      }
      if (seen.length >= 8) break;
    }
    return null;
  }

  Future<List<String>> _archiveSearch(String query) async {
    final uri = Uri.https('archive.org', '/advancedsearch.php', {
      'q': query,
      'fl[]': 'identifier',
      'rows': '6',
      'page': '1',
      'output': 'json',
      'sort[]': 'downloads desc',
    });

    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      return const [];
    }
    if (response.statusCode != 200) return const [];

    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      return const [];
    }
    if (decoded is! Map<String, dynamic>) return const [];
    final searchResponse = decoded['response'];
    if (searchResponse is! Map<String, dynamic>) return const [];
    final docs = searchResponse['docs'];
    if (docs is! List) return const [];

    final out = <String>[];
    for (final doc in docs) {
      if (doc is! Map<String, dynamic>) continue;
      final id = doc['identifier']?.toString() ?? '';
      if (id.isNotEmpty) out.add(id);
    }
    return out;
  }

  Future<_PreviewHit?> _archiveItemAudio({
    required String identifier,
    required String wantTitle,
    required String wantArtist,
    required int wantSeconds,
  }) async {
    final meta = await _getJsonMap(
      Uri(scheme: 'https', host: 'archive.org', path: '/metadata/$identifier'),
    );
    if (meta == null) return null;

    final details = meta['metadata'];
    final itemTitle = details is Map<String, dynamic>
        ? _normalize(_firstString(details['title']) ?? '')
        : '';
    if (itemTitle.isEmpty ||
        !(itemTitle == wantTitle ||
            itemTitle.contains(wantTitle) ||
            wantTitle.contains(itemTitle)) ||
        !versionCompatible(wantTitle, itemTitle)) {
      return null;
    }
    if (itemTitle.contains('playlist') ||
        itemTitle.contains('compilation') ||
        itemTitle.contains('megamix') ||
        itemTitle.contains('(mix)') ||
        itemTitle.contains(' dj mix') ||
        itemTitle.endsWith(' mix')) {
      return null;
    }

    final itemCreator = details is Map<String, dynamic>
        ? _archiveCreator(details['creator'])
        : '';
    if (wantArtist.isNotEmpty) {
      if (itemCreator.isEmpty) {
        if (!itemTitle.contains(wantArtist)) return null;
      } else {
        final creator = _normalize(itemCreator);
        if (!(creator == wantArtist ||
            creator.contains(wantArtist) ||
            wantArtist.contains(creator))) {
          return null;
        }
      }
    }

    final files = meta['files'];
    if (files is! List) return null;

    String? bestUrl;
    Duration? bestDuration;
    var bestBytes = -1;

    for (final file in files) {
      if (file is! Map<String, dynamic>) continue;
      final name = file['name']?.toString() ?? '';
      if (name.isEmpty) continue;
      final lower = name.toLowerCase();
      const audioExtensions = [
        'mp3',
        'ogg',
        'oga',
        'flac',
        'm4a',
        'mp4',
        'wav',
      ];
      if (!audioExtensions.contains(lower.split('.').last)) continue;
      if (lower.contains('sample') || lower.contains('preview')) continue;

      final bytes = int.tryParse(file['size']?.toString() ?? '') ?? 0;
      final fileDuration = _archiveLength(file['length']);

      if (isNonStudioVariant('$name $itemTitle', '$wantTitle $wantArtist')) {
        continue;
      }

      // Album siblings: other real songs in the same item (e.g. the rest
      // of an album) are recorded independent of this track's duration
      // window so one hit can resolve many tracks.
      if (_archiveSiblings.length < 24 &&
          (fileDuration == null || fileDuration.inSeconds >= 60)) {
        final key = siblingKey(name);
        if (key.isNotEmpty) {
          _archiveSiblings.putIfAbsent(
            key,
            () => (
              url:
                  'https://archive.org/download/$identifier/'
                  '${name.split('/').map(Uri.encodeComponent).join('/')}',
              seconds: fileDuration?.inSeconds ?? -1,
            ),
          );
        }
      }

      if (fileDuration != null) {
        if (fileDuration.inSeconds < 60) continue;
        if (wantSeconds > 60) {
          final secs = fileDuration.inSeconds;
          if (secs < (wantSeconds * 75) ~/ 100 ||
              secs > (wantSeconds * 160) ~/ 100) {
            continue;
          }
        }
      } else if (wantSeconds > 60) {
        continue;
      } else if (bytes < _minPlausibleFullTrackBytes) {
        continue;
      }

      final score = (fileDuration?.inSeconds ?? 0) * 1000 + bytes.clamp(0, 999);
      if (score <= bestBytes) continue;
      bestBytes = score;
      bestDuration = fileDuration;
      bestUrl =
          'https://archive.org/download/$identifier/'
          '${name.split('/').map(Uri.encodeComponent).join('/')}';
    }

    if (bestUrl == null) return null;
    final bytesServed = await _probeAudioUrl(bestUrl);
    if (bytesServed == null) return null;
    if (bestDuration == null &&
        bytesServed > 0 &&
        bytesServed < _minPlausibleFullTrackBytes) {
      return null;
    }

    return _PreviewHit(
      previewUrl: bestUrl,
      artworkUrl: 'https://archive.org/services/img/$identifier',
      duration: bestDuration,
      isFullLength: true,
    );
  }

  Future<_PreviewHit?> _fetchSearchEngineFullAudio({
    required String title,
    required String artist,
    int wantSeconds = 0,
  }) async {
    final cleanTitle = _cleanQuery(title);
    if (cleanTitle.isEmpty) return null;
    final wantTitle = _normalize(title);

    final queries = <String>[
      '"$cleanTitle" "${_cleanQuery(artist)}" mp3 full song',
      '"$cleanTitle" "${_cleanQuery(artist)}" audio',
      if (_cleanQuery(artist).isEmpty) '"$cleanTitle" mp3 full song',
    ];

    final candidates = <String>[];
    final seenText = <String>{};
    for (final query in queries) {
      final results = await _duckDuckGoSearch(query);
      for (final result in results) {
        if (candidates.length >= 6) break;
        if (!_isAllowlistedAudioHost(result.url)) continue;
        final text = _normalize(result.title);
        if (text.isEmpty ||
            !(text.contains(wantTitle) || wantTitle.contains(text))) {
          continue;
        }
        if (seenText.add(result.url)) candidates.add(result.url);
      }
      if (candidates.isNotEmpty) break;
    }

    for (final url in candidates) {
      final bytes = await _probeAudioUrl(url);
      if (bytes == null) continue;
      if (wantSeconds > 60) {
        if (bytes <= 0) continue;
        final estSeconds = bytes ~/ 16000;
        if (estSeconds < (wantSeconds * 75) ~/ 100 ||
            estSeconds > (wantSeconds * 160) ~/ 100) {
          continue;
        }
      }
      return _PreviewHit(previewUrl: url, duration: null, isFullLength: true);
    }
    return null;
  }

  static bool _isAllowlistedAudioHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isAbsolute) return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty) return false;
    return host == 'archive.org' ||
        host.endsWith('.archive.org') ||
        host.endsWith('archive.org') ||
        host.endsWith('.jamendo.com') ||
        host.endsWith('freemusicarchive.org') ||
        host.endsWith('musopen.org') ||
        host.endsWith('freepd.com') ||
        host.endsWith('incompetech.com') ||
        host.endsWith('ccmixter.org') ||
        host.endsWith('opsound.org');
  }

  static final _ddgLinkRegExp = RegExp(
    r'<a[^>]*href="([^"]+)"[^>]*>(.*?)</a>',
    dotAll: true,
  );

  Future<List<({String url, String title})>> _duckDuckGoSearch(
    String query,
  ) async {
    final uri = Uri.https('lite.duckduckgo.com', '/lite/', {'q': query});

    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      return const [];
    }
    if (response.statusCode != 200) return const [];

    final body = utf8.decode(response.bodyBytes, allowMalformed: true);
    final out = <({String url, String title})>[];
    for (final match in _ddgLinkRegExp.allMatches(body)) {
      if (out.length >= 12) break;
      final href = _resolveDdgHref(match.group(1) ?? '');
      if (href == null) continue;
      final text = _stripHtml(match.group(2) ?? '').trim();
      out.add((url: href, title: text));
    }
    return out;
  }

  static String? _resolveDdgHref(String href) {
    final raw = href.trim();
    if (raw.isEmpty) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null) return null;
    if (uri.host.contains('duckduckgo.com')) {
      final target = uri.queryParameters['uddg'];
      if (target == null || target.isEmpty) return null;
      return Uri.tryParse(target)?.toString();
    }
    if (uri.isAbsolute && (uri.scheme == 'http' || uri.scheme == 'https')) {
      return uri.toString();
    }
    return null;
  }

  static String _stripHtml(String value) {
    return value
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#x27;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String? _firstString(Object? value) {
    if (value is String && value.trim().isNotEmpty) return value.trim();
    if (value is List && value.isNotEmpty) {
      final first = value.first;
      if (first is String && first.trim().isNotEmpty) return first.trim();
    }
    return null;
  }

  static String _archiveCreator(Object? value) {
    if (value is String) return value;
    if (value is List) {
      return value.whereType<String>().join(', ');
    }
    return '';
  }

  static Duration? _archiveLength(Object? value) {
    if (value == null) return null;
    final raw = value.toString().trim();
    if (raw.isEmpty) return null;
    if (raw.contains(':')) {
      var total = 0;
      for (final part in raw.split(':')) {
        final n = int.tryParse(part.trim());
        if (n == null) return null;
        total = total * 60 + n;
      }
      return total > 0 ? Duration(seconds: total) : null;
    }
    final seconds = double.tryParse(raw);
    if (seconds == null || seconds <= 0) return null;
    return Duration(seconds: seconds.round());
  }

  Future<int?> _probeAudioUrl(String url) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null || !parsed.isAbsolute) return null;
    final isGoogleVideo = parsed.host.contains('googlevideo.com');
    if (isGoogleVideo && googlevideoCoolingDown) return null;

    void noteThrottle(int status) {
      if (isGoogleVideo && status == 429) {
        noteGooglevideoThrottle();
      }
    }

    // googlevideo CDN actively rejects HEAD requests with 403 Forbidden.
    // Skip HEAD for googlevideo to save roundtrips and avoid false throttles.
    if (!isGoogleVideo) {
      try {
        final head = await _client
            .head(parsed, headers: {'User-Agent': _browserUserAgent})
            .timeout(const Duration(seconds: 4));
        if (head.statusCode >= 200 && head.statusCode < 400) {
          final contentType = head.headers['content-type'] ?? '';
          if (!_looksLikeAudio(contentType)) {
            debugPrint('[Enrich] probe HEAD not-audio $contentType $url');
            return null;
          }
          return int.tryParse(head.headers['content-length'] ?? '') ?? 0;
        }
        if (head.statusCode != 403 &&
            head.statusCode != 405 &&
            head.statusCode != 501) {
          return null;
        }
      } catch (e) {
        debugPrint('[Enrich] probe HEAD error $e $url');
      }
    }

    try {
      final request = http.Request('GET', parsed);
      request.headers['User-Agent'] = isGoogleVideo
          ? ytAndroidUserAgent
          : _browserUserAgent;
      request.headers['Range'] = 'bytes=0-1';
      final streamed = await _client
          .send(request)
          .timeout(const Duration(seconds: 6));
      final ok =
          (streamed.statusCode == 200 || streamed.statusCode == 206) &&
          _looksLikeAudio(streamed.headers['content-type'] ?? '');
      await streamed.stream.take(1).drain<void>();
      if (!ok) {
        debugPrint(
          '[Enrich] probe GET ${streamed.statusCode} '
          '${streamed.headers['content-type']} $url',
        );
        noteThrottle(streamed.statusCode);
        return null;
      }
      final contentRange = streamed.headers['content-range'];
      final total = contentRange != null && contentRange.contains('/')
          ? int.tryParse(contentRange.split('/').last.trim()) ?? 0
          : int.tryParse(streamed.headers['content-length'] ?? '') ?? 0;
      return total;
    } catch (e) {
      debugPrint('[Enrich] probe GET error $e $url');
      return null;
    }
  }

  static bool _looksLikeAudio(String contentType) {
    final ct = contentType.toLowerCase();
    if (ct.contains('mpegurl') ||
        ct.contains('m3u8') ||
        ct.contains('x-scpls')) {
      return false;
    }
    return ct.startsWith('audio/') ||
        ct.contains('mpeg') ||
        ct.contains('mp4') ||
        ct.contains('ogg') ||
        ct.contains('flac') ||
        ct.contains('mp3') ||
        ct.contains('octet-stream');
  }

  Future<List<String>> _fetchLyrics({
    required String title,
    required String artist,
    String? album,
    Duration? duration,
  }) async {
    final hasArtist =
        artist.isNotEmpty &&
        artist.toLowerCase() != 'unknown artist' &&
        artist.toLowerCase() != 'spotify';
    final queries = hasArtist
        ? _lyricQueryVariants(title: title, artist: artist)
        : <({String title, String artist})>[];
    for (final q in queries) {
      try {
        final lrclib = await _fetchLyricsLrclib(
          title: q.title,
          artist: q.artist,
          album: album,
          duration: duration,
        );
        if (lrclib.isNotEmpty) return lrclib;
      } catch (_) {
        // try next variant
      }
    }
    for (final q in queries) {
      try {
        final ovh = await _fetchLyricsOvh(title: q.title, artist: q.artist);
        if (ovh.isNotEmpty) return ovh;
      } catch (_) {
        // try next variant / source
      }
    }
    return const [];
  }

  List<({String title, String artist})> _lyricQueryVariants({
    required String title,
    required String artist,
  }) {
    final out = <({String title, String artist})>[];
    void add(String t, String a) {
      t = t.trim();
      a = a.trim();
      if (t.isEmpty || a.isEmpty) return;
      if (!out.any((e) => e.title == t && e.artist == a)) {
        out.add((title: t, artist: a));
      }
    }

    add(title, artist);
    add(_cleanQuery(title), artist);
    add(_cleanQuery(title), _primaryArtist(artist));
    add(title, _primaryArtist(artist));
    return out;
  }

  static String _primaryArtist(String artist) {
    var a = artist
        .replaceAll(RegExp(r'\s+\(.*?\)'), '')
        .replaceAll(RegExp(r'\s*\[.*?\]'), '');
    for (final sep in [
      ' feat ',
      ' ft ',
      ' featuring ',
      ' with ',
      ' & ',
      ', ',
      ' x ',
      ' X ',
    ]) {
      final idx = a.toLowerCase().indexOf(sep);
      if (idx > 0) {
        a = a.substring(0, idx);
        break;
      }
    }
    return a.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  Future<List<String>> _fetchLyricsOvh({
    required String title,
    required String artist,
  }) async {
    final uri = Uri(
      scheme: 'https',
      host: 'api.lyrics.ovh',
      pathSegments: ['v1', artist.trim(), title.trim()],
    );

    try {
      final response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200) return const [];
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      if (decoded is! Map) return const [];
      final raw = decoded['lyrics'];
      if (raw is! String || raw.trim().isEmpty) return const [];
      final lines = _splitLyricLines(raw);
      debugPrint('Lyrics (ovh) for $title - $artist (${lines.length} lines)');
      return lines;
    } catch (_) {
      return const [];
    }
  }

  Future<List<String>> _fetchLyricsLrclib({
    required String title,
    required String artist,
    String? album,
    Duration? duration,
  }) async {
    try {
      final exact = await _fetchLrclibGet(
        title: title,
        artist: artist,
        album: album,
        duration: duration,
      );
      if (exact.isNotEmpty) return exact;
    } catch (_) {
      // fall through to search
    }
    try {
      return await _fetchLrclibSearch(title: title, artist: artist);
    } catch (_) {
      return const [];
    }
  }

  Future<List<String>> _fetchLrclibGet({
    required String title,
    required String artist,
    String? album,
    Duration? duration,
  }) async {
    final params = <String, String>{
      'artist_name': artist.trim(),
      'track_name': _cleanQuery(title),
    };
    final cleanAlbum = (album ?? '').trim();
    if (cleanAlbum.isNotEmpty) params['album_name'] = cleanAlbum;
    final seconds = duration?.inSeconds ?? 0;
    if (seconds > 0) params['duration'] = '$seconds';

    final uri = Uri.https('lrclib.net', '/api/get', params);
    final decoded = await _getJsonMap(uri);
    if (decoded == null) return const [];
    return _lyricsFromLrclibDoc(decoded, title: title, artist: artist);
  }

  Future<List<String>> _fetchLrclibSearch({
    required String title,
    required String artist,
  }) async {
    final cleaned = _cleanQuery(title);
    final attempts = <Map<String, String>>[
      {'artist_name': artist.trim(), 'track_name': cleaned},
      {'q': '$cleaned ${artist.trim()}'.trim()},
    ];
    for (final params in attempts) {
      final lines = await _fetchLrclibSearchParams(
        params,
        title: title,
        artist: artist,
      );
      if (lines.isNotEmpty) return lines;
    }
    return const [];
  }

  Future<List<String>> _fetchLrclibSearchParams(
    Map<String, String> params, {
    required String title,
    required String artist,
  }) async {
    final coolDown = _archiveCoolDownUntil;
    if (coolDown != null && DateTime.now().isBefore(coolDown)) {
      return const [];
    }
    final uri = Uri.https('lrclib.net', '/api/search', params);
    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 8));
    } catch (e) {
      debugPrint('[Enrich] archive-search error $e');
      return const [];
    }
    if (response.statusCode != 200) {
      debugPrint('[Enrich] archive-search status ${response.statusCode}');
      if (response.statusCode == 429 || response.statusCode == 403) {
        _archiveCoolDownUntil = DateTime.now().add(const Duration(minutes: 5));
      }
      return const [];
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
    } catch (_) {
      return const [];
    }
    if (decoded is! List || decoded.isEmpty) return const [];
    final matches = decoded
        .whereType<Map<String, dynamic>>()
        .where(
          (item) => _lyricsResultMatches(item, title: title, artist: artist),
        )
        .toList();
    if (matches.isEmpty) return const [];
    // Prefer synced results over plain regardless of provider ordering.
    for (final item in matches) {
      if (item['instrumental'] == true) continue;
      final synced = item['syncedLyrics'];
      if (synced is String && synced.trim().isNotEmpty) {
        final lines = _splitSyncedLines(synced);
        if (lines.isNotEmpty) return lines;
      }
    }
    for (final item in matches) {
      final lines = _lyricsFromLrclibDoc(item, title: title, artist: artist);
      if (lines.isNotEmpty) return lines;
    }
    return const [];
  }

  /// Rejects LRCLIB results that belong to another song or artist. Missing
  /// metadata is tolerated so lightweight `/api/get` responses still work.
  static bool _lyricsResultMatches(
    Map<String, dynamic> item, {
    required String title,
    required String artist,
  }) {
    final hitTitle = (item['trackName'] as String? ?? '').trim();
    final hitArtist = (item['artistName'] as String? ?? '').trim();
    final wantArtist = artist.trim();
    final hasArtist =
        wantArtist.isNotEmpty &&
        wantArtist.toLowerCase() != 'unknown artist' &&
        wantArtist.toLowerCase() != 'spotify';
    if (hitTitle.isNotEmpty) {
      final titleMatch = _youtubeTitleMatch(
        wantTitle: title,
        wantArtist: wantArtist,
        hitTitle: hitTitle,
        hitChannel: hitArtist,
      );
      if (!titleMatch.matches) return false;
    }
    if (hitArtist.isNotEmpty && hasArtist) {
      final artistMatch = _artistMatches(
        wantArtist: wantArtist,
        artistTokens: _artistTokens(title, wantArtist),
        hitTitle: hitTitle.isNotEmpty ? hitTitle : title,
        hitChannel: hitArtist,
      );
      if (!artistMatch) return false;
    }
    return true;
  }

  List<String> _lyricsFromLrclibDoc(
    Map<String, dynamic> decoded, {
    required String title,
    required String artist,
  }) {
    if (decoded['instrumental'] == true) return const [];
    final hasMetadata =
        (decoded['trackName'] as String? ?? '').trim().isNotEmpty ||
        (decoded['artistName'] as String? ?? '').trim().isNotEmpty;
    if (hasMetadata &&
        !_lyricsResultMatches(decoded, title: title, artist: artist)) {
      return const [];
    }

    final synced = decoded['syncedLyrics'];
    if (synced is String && synced.trim().isNotEmpty) {
      final lines = _splitSyncedLines(synced);
      if (lines.isNotEmpty) {
        debugPrint(
          'Lyrics (lrclib synced) for $title - $artist (${lines.length} lines)',
        );
        return lines;
      }
    }

    final plain = decoded['plainLyrics'];
    if (plain is String && plain.trim().isNotEmpty) {
      final lines = _splitLyricLines(plain);
      if (lines.isNotEmpty) {
        debugPrint(
          'Lyrics (lrclib) for $title - $artist (${lines.length} lines)',
        );
        return lines;
      }
    }
    return const [];
  }

  Future<Map<String, dynamic>?> _getJsonMap(Uri uri) async {
    final http.Response response;
    try {
      response = await _client
          .get(uri, headers: {'User-Agent': _browserUserAgent})
          .timeout(const Duration(seconds: 12));
    } catch (e) {
      debugPrint('[Enrich] json ${uri.host} error $e');
      return null;
    }
    if (response.statusCode != 200) {
      debugPrint('[Enrich] json ${uri.host} status ${response.statusCode}');
      if ((response.statusCode == 429 || response.statusCode == 403) &&
          uri.host.endsWith('archive.org')) {
        _archiveCoolDownUntil = DateTime.now().add(const Duration(minutes: 5));
      }
      return null;
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static List<String> _splitLyricLines(String raw) {
    return raw
        .split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !Song.isInstrumentalOrCueLine(l))
        .toList();
  }

  static List<String> _splitSyncedLines(String synced) {
    final out = <String>[];
    for (final line in synced.split('\n')) {
      final text = line.trim();
      final content = text.replaceAll(RegExp(r'^\s*\[.*?\]'), '').trim();
      if (content.isNotEmpty && !Song.isInstrumentalOrCueLine(text)) {
        out.add(text);
      }
    }
    return out;
  }

  static String _cleanQuery(String value) {
    var v = _stripVersionQualifiers(value)
        .replaceAll(RegExp(r'\(.*?\)', multiLine: true), ' ')
        .replaceAll(RegExp(r'\[.*?\]'), ' ')
        .replaceAll(
          RegExp(r'\b(feat|ft|featuring)\b\.?.*$', caseSensitive: false),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return v;
  }

  /// Words that do not identify a song and are commonly appended to YouTube
  /// upload titles. They are ignored when comparing a search result to the
  /// wanted track.
  static const Set<String> _titleNoiseWords = {
    'official',
    'audio',
    'video',
    'music',
    'lyric',
    'lyrics',
    'visualizer',
    'visualiser',
    'mv',
    'hd',
    '4k',
    '8k',
    'remaster',
    'remastered',
    'explicit',
    'clean',
    'full',
    'song',
    'track',
    'new',
    'latest',
    'feat',
    'ft',
    'featuring',
    'and',
    'the',
    'a',
    'an',
    'of',
    'to',
    'in',
    'on',
    'for',
    'with',
    'x',
    '2023',
    '2024',
    '2025',
    '2026',
  };

  static Set<String> _significantTitleTokens(
    String normalized, {
    Set<String> drop = const {},
  }) {
    return normalized
        .split(' ')
        .where(
          (w) =>
              w.isNotEmpty &&
              !_titleNoiseWords.contains(w) &&
              !drop.contains(w),
        )
        .toSet();
  }

  static Set<String> _artistWordSet(String artist, String channel) {
    final out = <String>{};
    for (final value in [artist, channel]) {
      for (final word in _normalize(value).split(' ')) {
        if (word.isNotEmpty) out.add(word);
      }
    }
    return out;
  }

  /// Removes a `feat.` / `ft.` / `featuring` clause from a title. Featured
  /// artists are optional metadata on YouTube uploads, so "Unreleased
  /// (feat. Bosx1ne...)" must still match "Unreleased (Mahirap na)".
  static String _stripFeatured(String value) {
    return value
        .replaceAll(
          RegExp(
            r'[\(\[\{]\s*(?:feat|ft|featuring)\.?\s+[^\)\]\}\(]*[\)\]\}]',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(
          RegExp(
            r'\b(?:feat|ft|featuring)\.?\s+[^\(\[]*$',
            caseSensitive: false,
          ),
          ' ',
        );
  }

  /// Removes bracketed version qualifiers such as "[Brian Cua Dance Remix]",
  /// "(Acoustic)", or "(Single Version)". The base song is still the same
  /// recording family, and leaving the qualifier in the wanted tokens made
  /// remix/acoustic catalog entries miss every YouTube result.
  /// Removes trailing `" - Radio Mix"`, `" - Studio Recording From ..."`
  /// style version suffixes. Spotify catalogs append these; the base song is
  /// the same recording and otherwise never matches its plain YouTube title.
  static final RegExp _trailingVersionQualifier = RegExp(
    r'\s+[-–—]\s+[^-]*\b(?:remix|mix|version|remaster(?:ed)?|acoustic|live|demo|edit|instrumental|karaoke|sped up|slowed|mono|stereo|radio|single|recording|performance)\b.*$',
    caseSensitive: false,
  );

  static String _stripVersionQualifiers(String value) {
    final bracketed = value.replaceAll(
      RegExp(
        r'[\(\[\{][^\)\]\}]*\b(?:remix|mix|version|remaster(?:ed)?|acoustic|live|demo|edit|instrumental|karaoke|sped up|slowed)\b[^\)\]\}]*[\)\]\}]',
        caseSensitive: false,
      ),
      ' ',
    );
    return bracketed.replaceAll(_trailingVersionQualifier, ' ');
  }

  /// Artist names listed in a title's `feat.` clause.
  static List<String> _featuredArtists(String title) {
    final match = RegExp(
      r'\b(?:feat|ft|featuring)\.?\s+([^\)\]\}\(]+)',
      caseSensitive: false,
    ).firstMatch(title);
    if (match == null) return const [];
    return (match.group(1) ?? '')
        .split(_featuredArtistSplit)
        .map(_normalize)
        .where((a) => a.length >= 2)
        .toList();
  }

  /// True when a YouTube title belongs to the wanted song.
  ///
  /// YouTube titles are usually `Artist - Song (Official Audio)` while the
  /// catalog title is `Song (feat. Artist)`. Removing the artist prefix and
  /// the common upload noise before comparing tokens makes those matches
  /// succeed without relaxing the artist check.
  static ({bool matches, bool exact}) _youtubeTitleMatch({
    required String wantTitle,
    required String wantArtist,
    required String hitTitle,
    required String hitChannel,
  }) {
    final wantCore = _normalize(
      _stripVersionQualifiers(_stripFeatured(wantTitle)),
    );
    final hitCore = _normalize(
      _stripVersionQualifiers(_stripFeatured(hitTitle)),
    );
    if (wantCore.isEmpty || hitCore.isEmpty) {
      return (matches: false, exact: false);
    }

    final drop = _artistWordSet(wantArtist, hitChannel)
      ..addAll(
        _featuredArtists(wantTitle).expand((a) => _normalize(a).split(' ')),
      );
    final wantTokens = _significantTitleTokens(wantCore, drop: drop);
    final hitTokens = _significantTitleTokens(hitCore, drop: drop);

    if (wantTokens.isEmpty || hitTokens.isEmpty) {
      final overlaps = hitCore.contains(wantCore) || wantCore.contains(hitCore);
      // Titles made only of artist/noise words ("Fast Song") collapse to no
      // tokens; a hit with the same collapse is still the exact title.
      final exact = overlaps && hitTokens.isEmpty && wantTokens.isEmpty;
      return (matches: overlaps, exact: exact);
    }

    final contains = hitTokens.containsAll(wantTokens);
    // Alternate-title parentheticals ("Unreleased (Mahirap na)") are fine;
    // unrelated words outside parentheses ("VENOM ... by Maroon 5 Memories")
    // mean a fan edit, not the original upload.
    final parenTokens = <String>{};
    for (final match in RegExp(
      r'[\(\[\{]([^\)\]\}]*)[\)\]\}]',
    ).allMatches(hitTitle)) {
      parenTokens.addAll(
        _significantTitleTokens(_normalize(match.group(1) ?? '')),
      );
    }
    final extra = hitTokens.difference(wantTokens).difference(parenTokens);
    final exact = contains && extra.isEmpty;
    return (matches: contains, exact: exact);
  }

  /// Case/space-insensitive containment used for artist and channel names
  /// ("The Cranberries" must match "TheCranberriesTV").
  static bool _looseContains(String haystack, String needle) {
    if (haystack.isEmpty || needle.isEmpty) return false;
    if (haystack.contains(needle)) return true;
    final compactHaystack = haystack.replaceAll(' ', '');
    final compactNeedle = needle.replaceAll(' ', '');
    return compactNeedle.isNotEmpty && compactHaystack.contains(compactNeedle);
  }

  /// Normalized artist tokens (primary artist, co-artists, featured artists).
  static List<String> _artistTokens(String title, String artist) {
    return <String>[...artist.split(_artistSplit), ..._featuredArtists(title)]
        .map(
          (a) => _normalize(
            a.replaceAll(
              RegExp(r'(records|music|topic|official)', caseSensitive: false),
              '',
            ),
          ),
        )
        .where((a) => a.length >= 2)
        .toList();
  }

  static bool _artistMatches({
    required String wantArtist,
    required List<String> artistTokens,
    required String hitTitle,
    required String hitChannel,
  }) {
    final channelOverlaps = _looseContains(hitChannel, wantArtist);
    final titleHasArtist = _looseContains(hitTitle, wantArtist);
    final cleanChannel = hitChannel.replaceAll('topic', '');
    final channelMatchesAny = artistTokens.any(
      (tok) =>
          _looseContains(cleanChannel, tok) ||
          (cleanChannel.length >= 3 && _looseContains(tok, cleanChannel)),
    );
    final titleMatchesAny = artistTokens.any(
      (tok) => _looseContains(hitTitle, tok),
    );
    return channelOverlaps ||
        titleHasArtist ||
        channelMatchesAny ||
        titleMatchesAny;
  }

  /// Rejects long mixes, lessons and slowed edits whose length is far from
  /// the catalog track. Unknown durations (0) are not judged.
  static bool _durationMatches(int hitSeconds, Duration? want) {
    final wantSeconds = want?.inSeconds ?? 0;
    if (hitSeconds <= 0 || wantSeconds <= 35) return true;
    final diff = (hitSeconds - wantSeconds).abs();
    return diff <= 15 || diff <= wantSeconds * 0.05;
  }

  /// Whether a title/channel string carries an official-upload marker. Used to
  /// allow label uploads (artist credited in the title) while keeping
  /// same-title covers on non-artist channels out.
  static bool _hasOfficialMarker(String lowered) =>
      lowered.contains('official audio') ||
      lowered.contains('[audio]') ||
      lowered.contains('(audio)') ||
      lowered.contains('official lyric') ||
      lowered.contains('lyric video') ||
      lowered.contains('official music video') ||
      lowered.contains('official video') ||
      lowered.contains('music video') ||
      lowered.endsWith('- topic');

  /// Whether a resolved video is the requested original recording.
  static bool _isOriginalYouTubeMatch({
    required String title,
    required String artist,
    required String hitTitle,
    required String hitAuthor,
  }) {
    if (!versionCompatible(title, hitTitle)) return false;
    if (isNonStudioVariant('$hitTitle $hitAuthor', '$title $artist')) {
      return false;
    }
    final match = _youtubeTitleMatch(
      wantTitle: title,
      wantArtist: artist,
      hitTitle: hitTitle,
      hitChannel: hitAuthor,
    );
    if (!match.exact) return false;
    final wantArtist = _normalize(artist);
    if (wantArtist.isEmpty) return true;
    final tokens = _artistTokens(title, artist);
    if (_artistMatches(
      wantArtist: wantArtist,
      artistTokens: tokens,
      hitTitle: '',
      hitChannel: _normalize(hitAuthor),
    )) {
      return true;
    }
    if (!_hasOfficialMarker('$hitTitle $hitAuthor'.toLowerCase())) {
      return false;
    }
    return _artistMatches(
      wantArtist: wantArtist,
      artistTokens: tokens,
      hitTitle: _normalize(hitTitle),
      hitChannel: '',
    );
  }

  static String _normalize(String value) {
    var v = value
        .toLowerCase()
        .replaceAll('é', 'e')
        .replaceAll('è', 'e')
        .replaceAll('á', 'a')
        .replaceAll('à', 'a')
        .replaceAll('ó', 'o')
        .replaceAll('ò', 'o')
        .replaceAll('í', 'i')
        .replaceAll('ú', 'u')
        .replaceAll('ñ', 'n');
    return v
        .replaceAll(RegExp(r'[^a-z0-9 ]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String? _hiResArtwork(Object? value) {
    if (value is! String || value.isEmpty) return null;
    return value.replaceFirst('100x100bb', '600x600bb');
  }

  static Duration? _durationFromMs(Object? value) {
    var ms = 0;
    if (value is int) {
      ms = value;
    } else if (value is num) {
      ms = value.toInt();
    }
    if (ms <= 0) return null;
    return Duration(milliseconds: ms);
  }

  void dispose() => _client.close();
}

class _YouTubeCandidate {
  final String videoId;
  final String title;
  final String channel;
  final int lengthSeconds;

  const _YouTubeCandidate({
    required this.videoId,
    required this.title,
    required this.channel,
    required this.lengthSeconds,
  });
}

class _YouTubeStream {
  final String url;
  final int lengthSeconds;
  final bool isProgressive;
  final String title;
  final String author;

  /// True when [url] is a YouTube HLS master playlist that must be
  /// materialised into a file before playback/download.
  final bool isHls;

  const _YouTubeStream({
    required this.url,
    required this.lengthSeconds,
    this.isProgressive = false,
    this.title = '',
    this.author = '',
    this.isHls = false,
  });
}

class _PreviewHit {
  final String previewUrl;
  final String? artworkUrl;
  final Duration? duration;
  final bool isFullLength;
  final bool isYouTube;
  final String? youtubeVideoId;

  /// Fragmented-MP4 HLS playlist that has to be downloaded into a file first.
  final bool isHls;

  const _PreviewHit({
    required this.previewUrl,
    this.artworkUrl,
    this.duration,
    this.isFullLength = false,
    this.isYouTube = false,
    this.youtubeVideoId,
    this.isHls = false,
  });
}

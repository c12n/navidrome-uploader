// NaviUpload for Windows.
//
// Desktop sibling of the NaviUpload iOS app: upload music straight
// into a Navidrome library — pick or drag-and-drop audio files or
// folders full of them, or
// paste a URL and let the companion server fetch it (direct audio
// links are saved as-is; page links such as YouTube go through yt-dlp
// on the server). The visual system mirrors Viu for Windows on
// purpose: Material 3 with the expressive scheme variant, the same
// enlarged text theme, big rounded cards and filled buttons, a
// navigation rail, and a row of selectable accent colors — with
// Navi Blue (the Navidrome record blue) as the default accent.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:win32_registry/win32_registry.dart';
import 'package:window_manager/window_manager.dart';
import 'package:windows_single_instance/windows_single_instance.dart';
import 'package:windows_taskbar/windows_taskbar.dart';

// ---------------------------------------------------------------------------
// Accents (Viu's curated set, reordered: Navi Blue first / default)
// ---------------------------------------------------------------------------

class Accent {
  final String name;
  final Color seed;
  const Accent(this.name, this.seed);
}

const List<Accent> kAccents = [
  Accent('Navi Blue', Color(0xFF1890EB)),
  Accent('Red', Color(0xFFE5323B)),
  Accent('Purple', Color(0xFF9D6BFF)),
  Accent('Pink', Color(0xFFFF5C8A)),
  Accent('Orange', Color(0xFFFF8A3D)),
  Accent('Green', Color(0xFF35C26B)),
  Accent('Teal', Color(0xFF2BB3A3)),
];

const List<String> kAudioExtensions = [
  'mp3', 'm4a', 'flac', 'wav', 'ogg', 'opus', 'aac', 'aif', 'aiff', 'wma',
];

/// This build's marketing version (kept in step with pubspec.yaml;
/// the update checker compares it against GitHub's latest release).
const String kAppVersion = '1.5.0';

/// Numeric dotted-version compare: is [candidate] newer than
/// [current]? ("0.10.0" > "0.9.9")
bool isNewerVersion(String candidate, String current) {
  List<int> parts(String v) =>
      v.split('.').map((p) => int.tryParse(p) ?? 0).toList();
  final a = parts(candidate);
  final b = parts(current);
  for (var i = 0; i < a.length || i < b.length; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

// ---------------------------------------------------------------------------
// Small formatting helpers (no intl dependency, like the rest of the app)
// ---------------------------------------------------------------------------

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB'];
  double value = bytes / 1024;
  int unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(value >= 100 ? 0 : 1)} ${units[unit]}';
}

String thousands(int n) {
  final s = n.toString();
  final b = StringBuffer();
  for (int i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) b.write(',');
    b.write(s[i]);
  }
  return b.toString();
}

String formatDateTime(DateTime d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${d.year}-${two(d.month)}-${two(d.day)} '
      '${two(d.hour)}:${two(d.minute)}';
}

String baseName(String path) => path.replaceAll('\\', '/').split('/').last;

// ---------------------------------------------------------------------------
// API models
// ---------------------------------------------------------------------------

class ApiException implements Exception {
  final String message;
  // HTTP status when the server answered, so callers can tell a
  // definitive 404 (session gone) from a transient failure (1.5.0).
  final int? statusCode;
  const ApiException(this.message, {this.statusCode});
  @override
  String toString() => message;
}

class HealthResult {
  final int libraryFiles;
  final bool scanConfigured;
  // Server feature flags (1.4.0): what this server build can do.
  final bool chunkedUploads;
  final bool playlists;
  final bool cueSplit;
  final int chunkSize;
  const HealthResult({
    required this.libraryFiles,
    required this.scanConfigured,
    this.chunkedUploads = false,
    this.playlists = false,
    this.cueSplit = false,
    this.chunkSize = 8 * 1024 * 1024,
  });
}

class UploadResult {
  final String savedAs;
  final int size;
  final bool scanTriggered;
  final String? via;
  final int alsoSaved;
  final String folder;
  final bool enriched;
  final String? metadataSource;
  final bool lyricsEmbedded;
  final String? matchedTitle;
  final List<UploadResult> files;
  final List<String> failedTracks;
  // How the server pulled a direct download down (0.5.0).
  final bool downloadAccelerated;
  final int downloadConnections;
  // What the song file itself reported (0.6.0 server extraction).
  final bool bundledArt;
  final int durationSeconds;
  final List<String> featuring;
  final String? artist;
  final String? album;

  const UploadResult({
    required this.savedAs,
    required this.size,
    required this.scanTriggered,
    this.via,
    this.alsoSaved = 0,
    this.folder = '',
    this.enriched = false,
    this.metadataSource,
    this.lyricsEmbedded = false,
    this.matchedTitle,
    this.files = const [],
    this.failedTracks = const [],
    this.downloadAccelerated = false,
    this.downloadConnections = 1,
    this.bundledArt = false,
    this.durationSeconds = 0,
    this.featuring = const [],
    this.artist,
    this.album,
  });

  factory UploadResult.fromJson(Map<String, dynamic> j) {
    final rawFiles = j['files'];
    final dl = j['download'];
    return UploadResult(
      savedAs: (j['saved_as'] ?? j['savedAs'] ?? '').toString(),
      size: (j['size'] as num?)?.toInt() ?? 0,
      scanTriggered:
          j['scan_triggered'] == true || j['scanTriggered'] == true,
      via: j['via'] as String?,
      alsoSaved: (j['also_saved'] as num?)?.toInt() ?? 0,
      folder: (j['folder'] as String?) ?? '',
      enriched: j['enriched'] == true,
      metadataSource: j['metadata_source'] as String?,
      lyricsEmbedded: j['lyrics_embedded'] == true,
      matchedTitle: j['matched_title'] as String?,
      files: rawFiles is List
          ? rawFiles
              .whereType<Map<String, dynamic>>()
              .map(UploadResult.fromJson)
              .toList()
          : const [],
      failedTracks: j['failed_tracks'] is List
          ? (j['failed_tracks'] as List).map((e) => e.toString()).toList()
          : const [],
      downloadAccelerated:
          dl is Map<String, dynamic> && dl['accelerated'] == true,
      downloadConnections: dl is Map<String, dynamic>
          ? (dl['connections'] as num?)?.toInt() ?? 1
          : 1,
      bundledArt: j['bundled_art'] == true,
      durationSeconds: (j['duration_seconds'] as num?)?.toInt() ?? 0,
      featuring: j['featuring'] is List
          ? (j['featuring'] as List).map((e) => e.toString()).toList()
          : const [],
      artist: j['artist'] as String?,
      album: j['album'] as String?,
    );
  }

  /// One short line per thing the server did to the file while
  /// saving it — shown under queue rows and URL results.
  List<String> get processingNotes {
    final notes = <String>[];
    if (enriched && matchedTitle != null) {
      notes.add('Tagged as "$matchedTitle"');
    } else if (enriched) {
      notes.add('Metadata cleaned up');
    }
    if (bundledArt) notes.add('Album art from the upload');
    if (lyricsEmbedded) notes.add('Lyrics embedded');
    if (durationSeconds > 0) {
      final m = durationSeconds ~/ 60;
      final s = (durationSeconds % 60).toString().padLeft(2, '0');
      notes.add('$m:$s');
    }
    if (featuring.isNotEmpty) notes.add('feat. ${featuring.join(', ')}');
    if (downloadAccelerated) {
      notes.add('⚡ Accelerated download ×$downloadConnections');
    }
    if (folder.isNotEmpty) notes.add('Filed under $folder');
    if (via != null) notes.add('via $via');
    if (failedTracks.isNotEmpty) {
      notes.add('${failedTracks.length} track'
          '${failedTracks.length == 1 ? '' : 's'} couldn\'t be downloaded');
    }
    return notes;
  }
}

class HistoryItem {
  final String name;
  final String source; // 'File' or 'URL'
  final DateTime at;
  final int size;
  final bool scanTriggered;
  final String savedAs;
  // Library sub-folder the server filed the song under ('' = root).
  final String folder;
  // True for entries merged in from the server's /recent list rather
  // than recorded by this app.
  final bool fromServer;
  // Tracks of a URL batch that failed to download ("Artist - Title"),
  // kept so History can offer a one-tap retry.
  final List<String> failedTracks;
  // The link a URL batch came from ('' for file uploads).
  final String sourceUrl;

  const HistoryItem({
    required this.name,
    required this.source,
    required this.at,
    required this.size,
    required this.scanTriggered,
    required this.savedAs,
    this.folder = '',
    this.fromServer = false,
    this.failedTracks = const [],
    this.sourceUrl = '',
  });

  HistoryItem withFailedTracks(List<String> tracks) => HistoryItem(
        name: name,
        source: source,
        at: at,
        size: size,
        scanTriggered: scanTriggered,
        savedAs: savedAs,
        folder: folder,
        fromServer: fromServer,
        failedTracks: tracks,
        sourceUrl: sourceUrl,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'source': source,
        'at': at.toIso8601String(),
        'size': size,
        'scanTriggered': scanTriggered,
        'savedAs': savedAs,
        'folder': folder,
        'failedTracks': failedTracks,
        'sourceUrl': sourceUrl,
      };

  factory HistoryItem.fromJson(Map<String, dynamic> j) => HistoryItem(
        name: j['name'] as String? ?? '',
        source: j['source'] as String? ?? 'File',
        at: DateTime.tryParse(j['at'] as String? ?? '') ?? DateTime.now(),
        size: (j['size'] as num?)?.toInt() ?? 0,
        scanTriggered: j['scanTriggered'] as bool? ?? false,
        savedAs: j['savedAs'] as String? ?? (j['name'] as String? ?? ''),
        folder: j['folder'] as String? ?? '',
        failedTracks: j['failedTracks'] is List
            ? [for (final t in j['failedTracks'] as List) t.toString()]
            : const [],
        sourceUrl: j['sourceUrl'] as String? ?? '',
      );
}

class LibraryStats {
  final int libraryFiles;
  final int uploadedTotal;
  final int uploadedBytes;
  final DateTime? lastUploadAt;
  const LibraryStats({
    required this.libraryFiles,
    required this.uploadedTotal,
    required this.uploadedBytes,
    this.lastUploadAt,
  });
}

/// One copy of a duplicated song (GET /duplicates).
class DuplicateFileInfo {
  final String file; // library-relative path
  final int size;
  final String title;
  final String artist;
  final String album;
  final double duration;
  const DuplicateFileInfo({
    required this.file,
    required this.size,
    required this.title,
    required this.artist,
    required this.album,
    required this.duration,
  });
  factory DuplicateFileInfo.fromJson(Map<String, dynamic> j) =>
      DuplicateFileInfo(
        file: j['file'] as String? ?? '',
        size: (j['size'] as num?)?.toInt() ?? 0,
        title: j['title'] as String? ?? '',
        artist: j['artist'] as String? ?? '',
        album: j['album'] as String? ?? '',
        duration: (j['duration'] as num?)?.toDouble() ?? 0,
      );
}

/// A song that exists more than once; files are biggest-first, so
/// files.first is the keeper.
class DuplicateGroupInfo {
  final String title;
  final String artist;
  final List<DuplicateFileInfo> files;
  final int wastedBytes;
  const DuplicateGroupInfo({
    required this.title,
    required this.artist,
    required this.files,
    required this.wastedBytes,
  });
  factory DuplicateGroupInfo.fromJson(Map<String, dynamic> j) =>
      DuplicateGroupInfo(
        title: j['title'] as String? ?? '',
        artist: j['artist'] as String? ?? '',
        files: j['files'] is List
            ? [
                for (final f in j['files'] as List)
                  DuplicateFileInfo.fromJson(f as Map<String, dynamic>)
              ]
            : const [],
        wastedBytes: (j['wasted_bytes'] as num?)?.toInt() ?? 0,
      );
}

class DuplicatesResult {
  final List<DuplicateGroupInfo> groups;
  final int groupCount;
  final int fileCount;
  final int wastedBytes;
  final int scanned;
  const DuplicatesResult({
    required this.groups,
    required this.groupCount,
    required this.fileCount,
    required this.wastedBytes,
    required this.scanned,
  });
  factory DuplicatesResult.fromJson(Map<String, dynamic> j) =>
      DuplicatesResult(
        groups: j['groups'] is List
            ? [
                for (final g in j['groups'] as List)
                  DuplicateGroupInfo.fromJson(g as Map<String, dynamic>)
              ]
            : const [],
        groupCount: (j['group_count'] as num?)?.toInt() ?? 0,
        fileCount: (j['file_count'] as num?)?.toInt() ?? 0,
        wastedBytes: (j['wasted_bytes'] as num?)?.toInt() ?? 0,
        scanned: (j['scanned'] as num?)?.toInt() ?? 0,
      );
}

class DeleteFilesResult {
  final List<String> deleted;
  final int errorCount;
  final bool scanTriggered;
  const DeleteFilesResult({
    required this.deleted,
    required this.errorCount,
    required this.scanTriggered,
  });
}

class ScanResult {
  final bool configured;
  final bool triggered;
  const ScanResult({required this.configured, required this.triggered});
}

class DuplicateCheck {
  final String name;
  final bool exists;
  final bool sameSize;
  const DuplicateCheck({
    required this.name,
    required this.exists,
    required this.sameSize,
  });
}

class LibraryMatch {
  final bool configured;
  final bool found;
  final String? matchedTitle;
  const LibraryMatch({
    required this.configured,
    required this.found,
    this.matchedTitle,
  });
}

// ---------------------------------------------------------------------------
// App state
// ---------------------------------------------------------------------------

class AppState extends ChangeNotifier {
  final NaviApi api = NaviApi();
  static const FlutterSecureStorage _secure = FlutterSecureStorage();
  SharedPreferences? _prefs;

  bool booted = false;

  String serverUrl = 'https://upload.07051969.xyz';
  String? token;

  // Optional per-user debrid keys, sent to the server with URL
  // downloads (X-TorBox-Key / X-Premiumize-Key). Blank means "use
  // whatever keys the server itself has configured".
  String? torboxKey;
  String? premiumizeKey;

  int accentIndex = 0;
  int appearanceMode = 2; // 0 system, 1 light, 2 dark (default dark)

  // Server-side processing preferences (Settings → Processing),
  // sent with every upload. File uploads stay untagged by default —
  // albums usually arrive already tagged.
  bool enrichURLs = true;
  bool enrichFiles = false;
  bool embedLyrics = true;
  bool sortFolders = false;
  bool skipDuplicates = true;

  // Windows shell preferences (1.4.0).
  bool trayEnabled = true;
  bool startWithWindows = false;
  bool explorerMenu = false;
  bool notificationsEnabled = true;
  bool watchFolderEnabled = false;
  String watchFolderPath = '';
  bool reviewTags = false;

  // Files the watch folder has already handed over, keyed
  // "path|size|mtimeMs": a replaced file (different size or
  // timestamp) is picked up again, the same file never is.
  Set<String> watchSeen = {};
  Set<String> watchBaselined = {};

  // Resumable-upload sessions the server is holding for us, keyed
  // "path|size|mtimeMs" -> upload id, so a restarted app picks a
  // half-sent album up where it stopped.
  Map<String, String> chunkSessions = {};

  // What the last /health said this server can do (1.4.0 features).
  bool serverChunked = false;
  bool serverPlaylists = false;
  bool serverCue = false;
  int serverChunkSize = 8 * 1024 * 1024;

  Accent get accent => kAccents[accentIndex.clamp(0, kAccents.length - 1)];

  ThemeMode get themeMode => switch (appearanceMode) {
        1 => ThemeMode.light,
        2 => ThemeMode.dark,
        _ => ThemeMode.system,
      };

  List<HistoryItem> history = [];

  // Last /health probe (null until the first test runs).
  bool checkingHealth = false;
  HealthResult? lastHealth;
  String? healthError;
  DateTime? lastHealthAt;
  // Verdict of the authenticated probe that follows a successful
  // /health (which itself needs no token): "accepted" / "rejected" /
  // "missing". Null when no verdict yet.
  String? tokenCheck;

  Future<void> boot() async {
    final prefs = await SharedPreferences.getInstance();
    _prefs = prefs;
    serverUrl =
        prefs.getString('naviupload_server_url') ?? serverUrl;
    accentIndex = prefs.getInt('naviupload_accent') ?? 0;
    appearanceMode = prefs.getInt('naviupload_appearance') ?? 2;
    enrichURLs = prefs.getBool('processing.enrichURLs') ?? true;
    enrichFiles = prefs.getBool('processing.enrichFiles') ?? false;
    embedLyrics = prefs.getBool('processing.embedLyrics') ?? true;
    sortFolders = prefs.getBool('processing.sortFolders') ?? false;
    skipDuplicates = prefs.getBool('processing.skipDuplicates') ?? true;
    trayEnabled = prefs.getBool('windows.tray') ?? true;
    startWithWindows = prefs.getBool('windows.startWithWindows') ?? false;
    explorerMenu = prefs.getBool('windows.explorerMenu') ?? false;
    notificationsEnabled = prefs.getBool('windows.notifications') ?? true;
    watchFolderEnabled = prefs.getBool('windows.watchEnabled') ?? false;
    watchFolderPath = prefs.getString('windows.watchPath') ?? '';
    reviewTags = prefs.getBool('windows.reviewTags') ?? false;
    watchSeen = (prefs.getStringList('windows.watchSeen') ?? []).toSet();
    watchBaselined =
        (prefs.getStringList('windows.watchBaselined') ?? []).toSet();
    final rawSessions = prefs.getString('windows.chunkSessions');
    if (rawSessions != null) {
      try {
        final decoded = jsonDecode(rawSessions);
        if (decoded is Map) {
          chunkSessions = decoded.map(
              (k, v) => MapEntry(k.toString(), v.toString()));
        }
      } catch (_) {
        chunkSessions = {};
      }
    }
    token = await _secure.read(key: 'upload_token');
    torboxKey = await _secure.read(key: 'torbox_api_key');
    premiumizeKey = await _secure.read(key: 'premiumize_api_key');
    final raw = prefs.getString('naviupload_history');
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          history = decoded
              .whereType<Map<String, dynamic>>()
              .map(HistoryItem.fromJson)
              .toList();
        }
      } catch (_) {
        // A corrupt history blob should never stop the app booting.
        history = [];
      }
    }
    booted = true;
    notifyListeners();
    unawaited(testConnection());
    unawaited(checkForUpdate());
  }

  Future<void> setServerUrl(String url) async {
    var v = url.trim();
    while (v.endsWith('/')) {
      v = v.substring(0, v.length - 1);
    }
    serverUrl = v;
    lastHealth = null;
    healthError = null;
    notifyListeners();
    await _prefs?.setString('naviupload_server_url', v);
  }

  Future<void> setToken(String value) async {
    final v = value.trim();
    token = v.isEmpty ? null : v;
    notifyListeners();
    if (v.isEmpty) {
      await _secure.delete(key: 'upload_token');
    } else {
      await _secure.write(key: 'upload_token', value: v);
    }
  }

  Future<void> setTorboxKey(String value) async {
    final v = value.trim();
    torboxKey = v.isEmpty ? null : v;
    notifyListeners();
    if (v.isEmpty) {
      await _secure.delete(key: 'torbox_api_key');
    } else {
      await _secure.write(key: 'torbox_api_key', value: v);
    }
  }

  Future<void> setPremiumizeKey(String value) async {
    final v = value.trim();
    premiumizeKey = v.isEmpty ? null : v;
    notifyListeners();
    if (v.isEmpty) {
      await _secure.delete(key: 'premiumize_api_key');
    } else {
      await _secure.write(key: 'premiumize_api_key', value: v);
    }
  }

  Future<void> setAccent(int i) async {
    accentIndex = i;
    notifyListeners();
    await _prefs?.setInt('naviupload_accent', i);
  }

  Future<void> setAppearance(int mode) async {
    appearanceMode = mode;
    notifyListeners();
    await _prefs?.setInt('naviupload_appearance', mode);
  }

  Future<void> setEnrichURLs(bool v) async {
    enrichURLs = v;
    notifyListeners();
    await _prefs?.setBool('processing.enrichURLs', v);
  }

  Future<void> setEnrichFiles(bool v) async {
    enrichFiles = v;
    notifyListeners();
    await _prefs?.setBool('processing.enrichFiles', v);
  }

  Future<void> setEmbedLyrics(bool v) async {
    embedLyrics = v;
    notifyListeners();
    await _prefs?.setBool('processing.embedLyrics', v);
  }

  Future<void> setSortFolders(bool v) async {
    sortFolders = v;
    notifyListeners();
    await _prefs?.setBool('processing.sortFolders', v);
  }

  Future<void> setSkipDuplicates(bool v) async {
    skipDuplicates = v;
    notifyListeners();
    await _prefs?.setBool('processing.skipDuplicates', v);
  }

  // --- Windows shell (1.4.0) ---------------------------------------

  Future<void> setTrayEnabled(bool v) async {
    trayEnabled = v;
    notifyListeners();
    await _prefs?.setBool('windows.tray', v);
    await applyTraySetting();
  }

  Future<void> setStartWithWindows(bool v) async {
    startWithWindows = v;
    notifyListeners();
    await _prefs?.setBool('windows.startWithWindows', v);
    await applyStartupSetting();
  }

  Future<void> setExplorerMenu(bool v) async {
    explorerMenu = v;
    notifyListeners();
    await _prefs?.setBool('windows.explorerMenu', v);
    await setExplorerMenuRegistration(v);
  }

  Future<void> setNotificationsEnabled(bool v) async {
    notificationsEnabled = v;
    notifyListeners();
    await _prefs?.setBool('windows.notifications', v);
  }

  Future<void> setWatchFolderEnabled(bool v) async {
    watchFolderEnabled = v;
    notifyListeners();
    await _prefs?.setBool('windows.watchEnabled', v);
  }

  Future<void> setWatchFolderPath(String v) async {
    watchFolderPath = v;
    notifyListeners();
    await _prefs?.setString('windows.watchPath', v);
  }

  Future<void> setReviewTags(bool v) async {
    reviewTags = v;
    notifyListeners();
    await _prefs?.setBool('windows.reviewTags', v);
  }

  /// Baseline a newly watched folder: mark everything currently
  /// in it as seen WITHOUT uploading it, and remember the folder
  /// as baselined so only files that arrive later ever upload.
  Future<void> baselineWatchFolder(String path, Set<String> keys) async {
    if (watchBaselined.contains(path)) return;
    watchBaselined = {...watchBaselined, path};
    await _prefs?.setStringList(
        'windows.watchBaselined', watchBaselined.toList());
    await markWatchSeen(keys);
  }

  Future<void> markWatchSeen(Set<String> keys) async {
    if (keys.isEmpty) return;
    watchSeen = {...watchSeen, ...keys};
    // Bound the remembered set by forgetting files that no longer
    // exist (1.5.0). The old hard cap dropped the oldest entries
    // whether or not the files were still there, and a folder
    // past the cap began re-uploading its old songs.
    if (watchSeen.length > 20000) {
      watchSeen = watchSeen
          .where((k) => File(k.split('|').first).existsSync())
          .toSet();
      if (watchSeen.length > 20000) {
        watchSeen = watchSeen.skip(watchSeen.length - 20000).toSet();
      }
    }
    await _prefs?.setStringList('windows.watchSeen', watchSeen.toList());
  }

  String? chunkSessionFor(String key) => chunkSessions[key];

  Future<void> saveChunkSession(String key, String uploadId) async {
    chunkSessions = {...chunkSessions, key: uploadId};
    await _prefs?.setString('windows.chunkSessions', jsonEncode(chunkSessions));
  }

  Future<void> clearChunkSession(String key) async {
    if (!chunkSessions.containsKey(key)) return;
    chunkSessions = {...chunkSessions}..remove(key);
    await _prefs?.setString('windows.chunkSessions', jsonEncode(chunkSessions));
  }

  Future<void> _saveHistory() async {
    await _prefs?.setString(
      'naviupload_history',
      jsonEncode(history.map((h) => h.toJson()).toList()),
    );
  }

  void addHistory(HistoryItem item) {
    history = [item, ...history];
    if (history.length > 200) {
      history = history.sublist(0, 200);
    }
    notifyListeners();
    unawaited(_saveHistory());
  }

  void clearHistory() {
    history = [];
    notifyListeners();
    unawaited(_saveHistory());
  }

  /// After a retry, replace one entry's still-failed track list (an
  /// empty list clears the retry offer).
  void replaceHistoryFailedTracks(HistoryItem old, List<String> remaining) {
    final i = history.indexOf(old);
    if (i < 0) return;
    final copy = [...history];
    copy[i] = old.withFailedTracks(remaining);
    history = copy;
    notifyListeners();
    unawaited(_saveHistory());
  }

  // --- Update checker -------------------------------------------------
  // GitHub's latest release vs this build, checked at most every 6
  // hours; the Upload page shows a small banner when one is newer.
  String? updateVersion;
  String? updateUrl;
  String? _dismissedUpdate;

  Future<void> checkForUpdate() async {
    final prefs = _prefs;
    if (prefs == null) return;
    _dismissedUpdate = prefs.getString('update.dismissedVersion');
    final lastMs = prefs.getInt('update.lastCheck') ?? 0;
    final stale = DateTime.now().millisecondsSinceEpoch - lastMs >
        6 * 3600 * 1000;
    if (stale) {
      await prefs.setInt(
          'update.lastCheck', DateTime.now().millisecondsSinceEpoch);
      try {
        final r = await http.get(
          Uri.parse(
              'https://api.github.com/repos/c12n/navidrome-uploader/releases/latest'),
          headers: const {'Accept': 'application/vnd.github+json'},
        );
        if (r.statusCode == 200) {
          final j = jsonDecode(r.body) as Map<String, dynamic>;
          var tag = (j['tag_name'] as String? ?? '');
          if (tag.startsWith('v')) tag = tag.substring(1);
          await prefs.setString('update.cachedVersion', tag);
          await prefs.setString(
              'update.cachedUrl', j['html_url'] as String? ?? '');
        }
      } catch (_) {
        // Offline or blocked: keep whatever was cached.
      }
    }
    final cached = prefs.getString('update.cachedVersion');
    final cachedUrl = prefs.getString('update.cachedUrl');
    if (cached != null &&
        cachedUrl != null &&
        cached != _dismissedUpdate &&
        isNewerVersion(cached, kAppVersion)) {
      updateVersion = cached;
      updateUrl = cachedUrl;
    } else {
      updateVersion = null;
      updateUrl = null;
    }
    notifyListeners();
  }

  Future<void> dismissUpdate() async {
    if (updateVersion != null) {
      _dismissedUpdate = updateVersion;
      await _prefs?.setString('update.dismissedVersion', updateVersion!);
    }
    updateVersion = null;
    updateUrl = null;
    notifyListeners();
  }

  Future<void> testConnection() async {
    if (checkingHealth) return;
    checkingHealth = true;
    notifyListeners();
    try {
      final h = await api.health();
      lastHealth = h;
      serverChunked = h.chunkedUploads;
      serverPlaylists = h.playlists;
      serverCue = h.cueSplit;
      if (h.chunkSize > 0) serverChunkSize = h.chunkSize;
      healthError = null;
      lastHealthAt = DateTime.now();
      // /health is public — also probe an authenticated endpoint so a
      // wrong token is caught here, not at the first upload.
      final t = token;
      if (t == null || t.isEmpty) {
        tokenCheck = 'missing';
      } else {
        try {
          tokenCheck = await api.recentStatus() == 200 ? 'accepted' : 'rejected';
        } catch (_) {
          tokenCheck = null;
        }
      }
    } catch (e) {
      lastHealth = null;
      healthError = e.toString();
      lastHealthAt = DateTime.now();
      tokenCheck = null;
    } finally {
      checkingHealth = false;
      notifyListeners();
    }
  }
}

final AppState appState = AppState();

/// Paths handed to this instance from outside the UI: a second
/// launch (Explorer right-click "Send to Navidrome", a double-click
/// while the app sits in the tray, command-line --add) or a drop
/// anywhere on the window. The upload page consumes them through the
/// same _addPaths flow as its own picker, so sidecars, duplicate
/// checks and playlists behave identically however files arrive.
final StreamController<List<String>> inboundPaths =
    StreamController<List<String>>.broadcast();
final StreamController<List<String>> inboundUrls =
    StreamController<List<String>>.broadcast();

// Broadcast streams drop events with no listener (1.5.0): paths or
// links arriving before their page subscribed used to vanish.
// Emitters buffer until a page drains them on subscribe.
final List<List<String>> _pendingInboundPaths = [];
final List<List<String>> _pendingInboundUrls = [];

void emitInboundPaths(List<String> paths) {
  if (paths.isEmpty) return;
  if (inboundPaths.hasListener) {
    inboundPaths.add(paths);
  } else {
    _pendingInboundPaths.add(paths);
  }
}

void emitInboundUrls(List<String> urls) {
  if (urls.isEmpty) return;
  if (inboundUrls.hasListener) {
    inboundUrls.add(urls);
  } else {
    _pendingInboundUrls.add(urls);
  }
}

List<List<String>> takePendingInboundPaths() {
  final out = [..._pendingInboundPaths];
  _pendingInboundPaths.clear();
  return out;
}

List<List<String>> takePendingInboundUrls() {
  final out = [..._pendingInboundUrls];
  _pendingInboundUrls.clear();
  return out;
}

/// Inbox file safety net for Explorer multi-select (1.5.0):
/// Windows starts one process per selected file, and the
/// single-instance pipe has no retry, so a burst can lose files.
/// Every launch first appends its --add paths here; the running
/// instance drains the file (own launch included — the queue's
/// duplicate detection absorbs the double delivery).
File? _inboxFile() {
  try {
    final base = Platform.environment['LOCALAPPDATA'];
    final dir = Directory(base != null && base.isNotEmpty
        ? '$base\\NaviUpload'
        : '${Directory.systemTemp.path}\\NaviUpload');
    dir.createSync(recursive: true);
    return File('${dir.path}\\inbox.jsonl');
  } catch (_) {
    return null;
  }
}

void writeInboxPaths(List<String> paths) {
  if (paths.isEmpty || !Platform.isWindows) return;
  try {
    _inboxFile()?.writeAsStringSync(
        '${jsonEncode({'paths': paths})}\n',
        mode: FileMode.append,
        flush: true);
  } catch (_) {
    // Best effort: the pipe forwarding still applies.
  }
}

void drainInbox() {
  if (!Platform.isWindows) return;
  try {
    final inbox = _inboxFile();
    if (inbox == null || !inbox.existsSync()) return;
    final processing = File('${inbox.path}.$pid.processing');
    inbox.renameSync(processing.path);
    final lines = processing.readAsLinesSync();
    processing.deleteSync();
    final paths = <String>[];
    for (final line in lines) {
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map && decoded['paths'] is List) {
          paths.addAll([
            for (final p in decoded['paths'] as List)
              if (p is String &&
                  FileSystemEntity.typeSync(p) !=
                      FileSystemEntityType.notFound)
                p,
          ]);
        }
      } catch (_) {
        // Skip a torn line.
      }
    }
    emitInboundPaths(paths);
  } catch (_) {
    // Another drain won the rename, or the folder is unavailable.
  }
}

/// Ask the running window to come to the front (a second launch with
/// nothing to add, or the tray's Open item).
final StreamController<void> inboundShow =
    StreamController<void>.broadcast();

/// True while a file drag hovers anywhere over the window.
final ValueNotifier<bool> dragHover = ValueNotifier<bool>(false);

/// One-line queue summary mirrored into the tray tooltip.
final ValueNotifier<String> trayStatus =
    ValueNotifier<String>('NaviUpload');

// ---------------------------------------------------------------------------
// Windows shell integration (1.4.0): tray icon, single-instance
// hand-off, Explorer right-click verb, start-with-Windows entry,
// taskbar progress and toast notifications. The Dart side is one
// half; the other (window class, first-frame show) is the generated
// runner, patched by windows_overlay/patch_windows.py as before.
// ---------------------------------------------------------------------------

/// Fixed identity for Windows toast notifications. The AUMID and
/// GUID are chosen once and must never change, or Windows stops
/// routing toast clicks back to this app.
const String kToastAppUserModelId = 'c12n.NaviUpload';
const String kToastGuid = 'f5bd8dff-4533-4fde-b872-2e6994d60686';

final FlutterLocalNotificationsPlugin _notifications =
    FlutterLocalNotificationsPlugin();
bool _toastsReady = false;

Future<void> _initToasts() async {
  if (!Platform.isWindows) return;
  try {
    _toastsReady = await _notifications.initialize(
          settings: const InitializationSettings(
            windows: WindowsInitializationSettings(
              appName: 'NaviUpload',
              appUserModelId: kToastAppUserModelId,
              guid: kToastGuid,
            ),
          ),
          onDidReceiveNotificationResponse: (_) {
            inboundShow.add(null);
          },
        ) ??
        false;
  } catch (_) {
    _toastsReady = false;
  }
}

/// Toast when a queue run finishes (Settings can switch these off).
Future<void> showUploadToast({required int done, required int failed}) async {
  if (!Platform.isWindows || !appState.notificationsEnabled || !_toastsReady) {
    return;
  }
  final body = failed > 0
      ? '$done uploaded, $failed failed'
      : done == 1
          ? '1 song uploaded to your Navidrome library'
          : '$done songs uploaded to your Navidrome library';
  try {
    await _notifications.show(
      id: 1,
      title: 'NaviUpload',
      body: body,
      notificationDetails: const NotificationDetails(
        windows: WindowsNotificationDetails(),
      ),
    );
  } catch (_) {
    // A failed toast must never disturb the queue.
  }
}

Future<void> setTaskbarProgress(int finished, int total) async {
  if (!Platform.isWindows || total <= 0) return;
  try {
    await WindowsTaskbar.setProgressMode(TaskbarProgressMode.normal);
    await WindowsTaskbar.setProgress(finished, total);
  } catch (_) {
    // Taskbar progress is decoration only.
  }
}

Future<void> resetTaskbarProgress() async {
  if (!Platform.isWindows) return;
  try {
    await WindowsTaskbar.setProgressMode(TaskbarProgressMode.noProgress);
  } catch (_) {}
}

Future<void> showAppWindow() async {
  try {
    await windowManager.show();
    await windowManager.focus();
  } catch (_) {}
}

Future<void> _quitApp() async {
  try {
    await trayManager.destroy();
  } catch (_) {}
  try {
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
  } catch (_) {}
}

/// Tray and window events. Closing the window parks the app in
/// the tray while the tray is enabled (uploads keep running);
/// Quit lives in the tray menu, and closing quits outright when
/// the tray is off.
class _ShellHandler with TrayListener, WindowListener {
  @override
  void onWindowClose() {
    if (appState.trayEnabled) {
      unawaited(windowManager.hide());
    } else {
      unawaited(_quitApp());
    }
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(showAppWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    if (menuItem.key == 'show') {
      unawaited(showAppWindow());
    } else if (menuItem.key == 'quit') {
      unawaited(_quitApp());
    }
  }
}

final _ShellHandler _shellHandler = _ShellHandler();

void _syncTrayTip() {
  if (!Platform.isWindows || !appState.trayEnabled) return;
  unawaited(() async {
    try {
      await trayManager.setToolTip(trayStatus.value);
    } catch (_) {}
  }());
}

/// Apply the tray setting: build the icon and menu, or remove the
/// icon entirely.
Future<void> applyTraySetting() async {
  if (!Platform.isWindows) return;
  try {
    if (!appState.trayEnabled) {
      await trayManager.destroy();
      return;
    }
    await trayManager.setIcon('windows_overlay/app_icon.ico');
    await trayManager.setToolTip(trayStatus.value);
    await trayManager.setContextMenu(Menu(items: [
      MenuItem(key: 'show', label: 'Open NaviUpload'),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: 'Quit'),
    ]));
  } catch (_) {
    // The tray is a convenience; it must never break startup.
  }
}

/// Apply the start-with-Windows setting: the per-user Run key,
/// rewritten on every launch while enabled because the app lives
/// in a zip folder the user can move.
Future<void> applyStartupSetting() async {
  if (!Platform.isWindows) return;
  try {
    final key = Registry.openPath(
      RegistryHive.currentUser,
      path: r'Software\Microsoft\Windows\CurrentVersion\Run',
      desiredAccessRights: AccessRights.allAccess,
    );
    try {
      if (appState.startWithWindows) {
        key.createValue(RegistryValue.string(
            'NaviUpload', '"${Platform.resolvedExecutable}" --minimized'));
      } else {
        try {
          key.deleteValue('NaviUpload');
        } catch (_) {
          // Already absent.
        }
      }
    } finally {
      key.close();
    }
  } catch (_) {}
}

/// Open (creating as needed) a key path under HKCU, one level at a
/// time — RegOpenKeyEx cannot create, and createKey only nests one
/// level under an open key.
RegistryKey _openOrCreatePath(List<String> parts) {
  var key = Registry.openPath(RegistryHive.currentUser,
      desiredAccessRights: AccessRights.allAccess);
  for (final part in parts) {
    final next = key.createKey(part);
    key.close();
    key = next;
  }
  return key;
}

/// Register or remove the Explorer right-click verb "Send to
/// Navidrome". Scoped deliberately (design review): the shared
/// audio association, the .cue/.m3u/.m3u8/.zip extensions, and
/// folders — not every file type. Per-user (HKCU), so no admin
/// rights; re-registering on launch keeps the stored exe path
/// correct when the zip folder moves.
Future<void> setExplorerMenuRegistration(bool enabled) async {
  if (!Platform.isWindows) return;
  const roots = <List<String>>[
    ['Software', 'Classes', 'SystemFileAssociations', 'audio', 'shell'],
    ['Software', 'Classes', '.cue', 'shell'],
    ['Software', 'Classes', '.m3u', 'shell'],
    ['Software', 'Classes', '.m3u8', 'shell'],
    ['Software', 'Classes', '.zip', 'shell'],
    ['Software', 'Classes', 'Directory', 'shell'],
  ];
  try {
    for (final parts in roots) {
      final shell = _openOrCreatePath(parts);
      try {
        if (enabled) {
          final verb = shell.createKey('NaviUpload');
          try {
            verb.createValue(RegistryValue.string('', 'Send to Navidrome'));
            verb.createValue(
                RegistryValue.string('MultiSelectModel', 'Player'));
            verb.createValue(RegistryValue.string(
                'Icon', '"${Platform.resolvedExecutable}",0'));
            final command = verb.createKey('command');
            try {
              command.createValue(RegistryValue.string(
                  '', '"${Platform.resolvedExecutable}" --add "%1"'));
            } finally {
              command.close();
            }
          } finally {
            verb.close();
          }
        } else {
          try {
            shell.deleteKey('NaviUpload', recursive: true);
          } catch (_) {
            // Already gone.
          }
        }
      } finally {
        shell.close();
      }
    }
  } catch (_) {
    // Shell integration is best-effort.
  }
}

/// Split a launch command line into what the app should do with
/// it: paths to queue (--add values and bare positional paths),
/// URLs (--url values) and whether to start hidden (--minimized,
/// how the start-with-Windows entry launches).
({List<String> paths, List<String> urls, bool minimized}) parseInboundArgs(
    List<String> args) {
  final paths = <String>[];
  final urls = <String>[];
  var minimized = false;
  var mode = '';
  for (final arg in args) {
    if (arg == '--minimized') {
      minimized = true;
      mode = '';
    } else if (arg == '--add') {
      mode = 'add';
    } else if (arg == '--url') {
      mode = 'url';
    } else if (arg.startsWith('--')) {
      mode = '';
    } else if (mode == 'url' || (mode == '' && arg.contains('://'))) {
      urls.add(arg);
      mode = '';
    } else {
      paths.add(arg);
      mode = '';
    }
  }
  return (paths: paths, urls: urls, minimized: minimized);
}

/// Route one launch's arguments into the running app. Any second
/// launch also raises the window — that is what a double-click on
/// the exe while the app sits in the tray means.
void handleInboundArgs(List<String> args, {bool raise = true}) {
  final parsed = parseInboundArgs(args);
  emitInboundUrls(parsed.urls);
  emitInboundPaths(parsed.paths);
  if (raise) inboundShow.add(null);
}

// ---------------------------------------------------------------------------
// API client for the NaviUpload companion server
// ---------------------------------------------------------------------------

class NaviApi {
  Uri _uri(String path) {
    var base = appState.serverUrl.trim();
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return Uri.parse('$base$path');
  }

  Map<String, String> get _authHeaders {
    final t = appState.token;
    if (t == null || t.isEmpty) return const {};
    return {'X-Upload-Token': t};
  }

  /// The user's own debrid keys, when saved in Settings. The server
  /// prefers these over its configured keys; absent means server keys.
  Map<String, String> get _debridHeaders {
    final headers = <String, String>{};
    final tb = appState.torboxKey;
    if (tb != null && tb.isNotEmpty) headers['X-TorBox-Key'] = tb;
    final pm = appState.premiumizeKey;
    if (pm != null && pm.isNotEmpty) headers['X-Premiumize-Key'] = pm;
    return headers;
  }

  /// Pull the server's own error message out of a response body.
  /// The companion answers {"error": "..."}; stock FastAPI errors use
  /// {"detail": "..."}. Either way the UI shows the server's words,
  /// never a generic "something went wrong".
  String _serverMessage(http.Response r) {
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map) {
        final msg = decoded['error'] ?? decoded['detail'] ?? decoded['message'];
        if (msg != null) return msg.toString();
      }
    } catch (_) {
      // Not JSON — fall through to the raw body.
    }
    final body = r.body.trim();
    if (body.isNotEmpty) return 'HTTP ${r.statusCode}: $body';
    return 'HTTP ${r.statusCode}';
  }

  UploadResult _parseUpload(http.Response r) {
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map<String, dynamic>) {
        return UploadResult.fromJson(decoded);
      }
    } catch (_) {
      // Fall through to the generic-but-honest error below.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// Status code of an authenticated GET /recent — 200 means the
  /// saved token is the server's token, 401 means it is not.
  Future<int> recentStatus() async {
    final r = await http
        .get(_uri('/recent'), headers: _authHeaders)
        .timeout(const Duration(seconds: 15));
    return r.statusCode;
  }

  Future<HealthResult> health() async {
    final http.Response r;
    try {
      r = await http
          .get(_uri('/health'), headers: _authHeaders)
          .timeout(const Duration(seconds: 15));
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map) {
        final features = decoded['features'];
        final f = features is Map ? features : const {};
        return HealthResult(
          libraryFiles:
              (decoded['library_files'] as num?)?.toInt() ??
                  (decoded['libraryFiles'] as num?)?.toInt() ??
                  0,
          scanConfigured: decoded['scan_configured'] == true ||
              decoded['scanConfigured'] == true,
          chunkedUploads: f['chunked_uploads'] == true,
          playlists: f['playlists'] == true,
          cueSplit: f['cue_split'] == true,
          chunkSize: (decoded['chunk_size'] as num?)?.toInt() ??
              8 * 1024 * 1024,
        );
      }
    } catch (_) {
      // Fall through.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// Multipart upload of one file with real byte-counted progress.
  /// The body is assembled by hand and streamed through a counting
  /// transformer, so [onProgress] reports sent/total for the file
  /// bytes themselves (plus the tiny multipart framing).
  Future<UploadResult> uploadFile(
    File file,
    String displayName, {
    bool enrich = false,
    bool lyrics = false,
    bool sort = false,
    File? cover,
    File? lyricsFile,
    Map<String, String>? tagOverrides,
    required void Function(double progress) onProgress,
  }) async {
    final fileLength = await file.length();
    final boundary =
        'naviupload-${DateTime.now().millisecondsSinceEpoch.toRadixString(16)}';
    String safe(String name) {
      var s = name
          .replaceAll('"', "'")
          .replaceAll('\r', ' ')
          .replaceAll('\n', ' ');
      return s.isEmpty ? 'upload' : s;
    }

    final safeName = safe(displayName);
    // The processing flags ride along as plain form fields ahead of
    // the file part, in the same hand-assembled multipart body.
    String formField(String name, bool value) => '--$boundary\r\n'
        'Content-Disposition: form-data; name="$name"\r\n\r\n'
        '${value ? 'true' : 'false'}\r\n';
    String textField(String name, String value) => '--$boundary\r\n'
        'Content-Disposition: form-data; name="$name"\r\n\r\n'
        '$value\r\n';
    String partHeader(String field, String filename) => '--$boundary\r\n'
        'Content-Disposition: form-data; name="$field"; '
        'filename="${safe(filename)}"\r\n'
        'Content-Type: application/octet-stream\r\n\r\n';
    String baseName(String p) =>
        p.replaceAll('\\', '/').split('/').last;

    final headerBuffer = StringBuffer()
      ..write(formField('enrich', enrich))
      ..write(formField('lyrics', lyrics))
      ..write(formField('sort', sort));
    // Tag fixer edits (1.4.0) ride as one JSON form field; the
    // server applies them to the library copy after saving.
    if (tagOverrides != null && tagOverrides.isNotEmpty) {
      headerBuffer
          .write(textField('tag_overrides', jsonEncode(tagOverrides)));
    }
    headerBuffer.write(partHeader('file', safeName));
    final header = utf8.encode(headerBuffer.toString());
    final footer = utf8.encode('\r\n--$boundary--\r\n');

    // Album art / lyrics sidecars (0.6.0) ride as extra file parts
    // after the song; the server embeds them into it.
    final extras = <(List<int>, File)>[];
    var extrasLength = 0;
    for (final (field, extra) in [
      ('cover', cover),
      ('lyrics_file', lyricsFile),
    ]) {
      if (extra == null) continue;
      final h = utf8.encode(
          '\r\n${partHeader(field, baseName(extra.path))}');
      final len = await extra.length();
      extras.add((h, extra));
      extrasLength += h.length + len;
    }
    final total = header.length + fileLength + extrasLength + footer.length;

    var sent = 0;
    Stream<List<int>> body() async* {
      sent += header.length;
      onProgress(total == 0 ? 0 : sent / total);
      yield header;
      await for (final chunk in file.openRead()) {
        sent += chunk.length;
        onProgress(total == 0 ? 0 : sent / total);
        yield chunk;
      }
      for (final (h, extra) in extras) {
        sent += h.length;
        onProgress(total == 0 ? 0 : sent / total);
        yield h;
        await for (final chunk in extra.openRead()) {
          sent += chunk.length;
          onProgress(total == 0 ? 0 : sent / total);
          yield chunk;
        }
      }
      yield footer;
    }

    final req = http.StreamedRequest('POST', _uri('/upload'));
    req.headers.addAll(_authHeaders);
    req.headers['Content-Type'] = 'multipart/form-data; boundary=$boundary';
    req.contentLength = total;
    // addStream applies backpressure (1.5.0): the old listen()
    // buffered the whole file in memory as fast as the disk could
    // read it, and the progress bar jumped straight to 100%.
    unawaited(req.sink.addStream(body()).then((_) => req.sink.close(),
        onError: (Object e, StackTrace st) {
      req.sink.addError(e, st);
    }));

    final http.Response r;
    try {
      final streamed = await req.send();
      r = await http.Response.fromStream(streamed);
    } on ApiException {
      rethrow;
    } catch (e) {
      throw ApiException('Upload failed: $e');
    }
    return _parseUpload(r);
  }

  Future<UploadResult> uploadUrl(
    String url, {
    bool enrich = false,
    bool lyrics = false,
    bool sort = false,
  }) async {
    // Async job mode (1.5.0): a long link job outlives the tunnel's
    // response window, so the server answers with a job id at once
    // and the result is polled. An older server that does not know
    // the flag simply runs the job synchronously and returns the
    // result shape, which is handled below.
    final http.Response r;
    try {
      r = await http.post(
        _uri('/url'),
        headers: {
          'Content-Type': 'application/json',
          ..._authHeaders,
          ..._debridHeaders,
        },
        body: jsonEncode({
          'url': url,
          'enrich': enrich,
          'lyrics': lyrics,
          'sort': sort,
          'async': true,
        }),
      );
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    Object? decoded;
    try {
      decoded = jsonDecode(r.body);
    } catch (_) {
      decoded = null;
    }
    if (decoded is Map && decoded['job_id'] != null) {
      final jobId = decoded['job_id'].toString();
      // Poll for up to an hour: a 50-track Spotify playlist is
      // legitimately slow, and giving up early only invites a
      // duplicate retry (the server record prevents it anyway).
      for (var i = 0; i < 1200; i++) {
        await Future<void>.delayed(const Duration(seconds: 3));
        final http.Response s;
        try {
          s = await http
              .get(_uri('/url/status?job_id=$jobId'),
                  headers: _authHeaders)
              .timeout(const Duration(seconds: 30));
        } catch (_) {
          continue; // transient: keep polling
        }
        if (s.statusCode == 404) {
          throw const ApiException(
              'The server restarted during that download. '
              'Submit the link again.');
        }
        if (s.statusCode < 200 || s.statusCode >= 300) continue;
        Object? body;
        try {
          body = jsonDecode(s.body);
        } catch (_) {
          continue;
        }
        if (body is Map && body['state'] == 'done') {
          final result = body['result'];
          if (result is Map<String, dynamic>) {
            return UploadResult.fromJson(result);
          }
          throw const ApiException(
              'The server answered with an unreadable reply.');
        }
        if (body is Map && body['state'] == 'error') {
          throw ApiException(
              (body['error'] ?? 'That link could not be fetched.')
                  .toString());
        }
      }
      throw const ApiException(
          'That link is taking over an hour; check History later '
          'before submitting it again.');
    }
    return _parseUpload(r);
  }

  /// Ask Navidrome (through the server) to rescan the library now.
  // --- Chunked (resumable) uploads (1.4.0) -------------------------

  Future<({String id, int chunkSize})> chunkInit(
      String filename, int size) async {
    final r = await http
        .post(_uri('/upload/init'),
            headers: {..._authHeaders, 'Content-Type': 'application/json'},
            body: jsonEncode({'filename': filename, 'size': size}))
        .timeout(const Duration(seconds: 30));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    final decoded = jsonDecode(r.body);
    if (decoded is Map && decoded['upload_id'] != null) {
      return (
        id: decoded['upload_id'].toString(),
        chunkSize: (decoded['chunk_size'] as num?)?.toInt() ?? 8 * 1024 * 1024,
      );
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// How many bytes of this session the server actually holds —
  /// and, once a complete has landed, its stored result.
  Future<({int received, String state, Map<String, dynamic>? result})>
      chunkStatus(String uploadId) async {
    final r = await http
        .get(_uri('/upload/status?upload_id=$uploadId'),
            headers: _authHeaders)
        .timeout(const Duration(seconds: 30));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    final decoded = jsonDecode(r.body);
    if (decoded is Map) {
      final result = decoded['result'];
      return (
        received: (decoded['received'] as num?)?.toInt() ?? 0,
        state: (decoded['state'] ?? 'receiving').toString(),
        result: result is Map<String, dynamic> ? result : null,
      );
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  Future<int> chunkPut(String uploadId, int offset, List<int> bytes) async {
    final r = await http
        .put(_uri('/upload/chunk?upload_id=$uploadId&offset=$offset'),
            headers: {
              ..._authHeaders,
              'Content-Type': 'application/octet-stream',
            },
            body: bytes)
        .timeout(const Duration(minutes: 3));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    final decoded = jsonDecode(r.body);
    if (decoded is Map) {
      return (decoded['received'] as num?)?.toInt() ?? offset + bytes.length;
    }
    return offset + bytes.length;
  }

  Future<UploadResult> chunkComplete(
    String uploadId, {
    required bool enrich,
    required bool lyrics,
    required bool sort,
    String? cueText,
    String? sha256,
    Map<String, String>? tagOverrides,
    String? coverB64,
    String? lyricsB64,
  }) async {
    // No timeout: completing can mean splitting a cue album and
    // enriching every track, which legitimately takes minutes.
    final r = await http.post(_uri('/upload/complete'),
        headers: {..._authHeaders, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'upload_id': uploadId,
          'enrich': enrich,
          'lyrics': lyrics,
          'sort': sort,
          if (cueText != null) 'cue': cueText,
          if (sha256 != null) 'sha256': sha256,
          if (tagOverrides != null) 'tag_overrides': tagOverrides,
          if (coverB64 != null) 'cover_b64': coverB64,
          if (lyricsB64 != null) 'lyrics_b64': lyricsB64,
        }));
    return _parseUpload(r);
  }

  Future<void> chunkCancel(String uploadId) async {
    try {
      await http
          .delete(_uri('/upload/session?upload_id=$uploadId'),
              headers: _authHeaders)
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      // Best effort: an un-cancelled session expires on its own.
    }
  }

  static Future<List<int>> _readUpTo(RandomAccessFile raf, int want) async {
    final out = <int>[];
    var remaining = want;
    while (remaining > 0) {
      final step = remaining > 1024 * 1024 ? 1024 * 1024 : remaining;
      final block = await raf.read(step);
      if (block.isEmpty) break;
      out.addAll(block);
      remaining -= block.length;
    }
    return out;
  }

  /// Upload [file] in chunks the server keeps between requests, so
  /// an interrupted upload resumes from the server's own byte count
  /// instead of starting over — even across app restarts, because
  /// the session id is persisted per file (path + size + mtime).
  /// The whole file's SHA-256 rides the complete call, so the
  /// server saves the song only when the assembled bytes are
  /// provably the file on this disk.
  Future<UploadResult> uploadFileChunked(
    File file,
    String displayName, {
    bool enrich = false,
    bool lyrics = false,
    bool sort = false,
    String? cueText,
    Map<String, String>? tagOverrides,
    String? coverB64,
    String? lyricsB64,
    required void Function(double progress) onProgress,
  }) async {
    final size = await file.length();
    final mtime = (await file.lastModified()).millisecondsSinceEpoch;
    final key = '${file.path}|$size|$mtime';
    var chunkSize = appState.serverChunkSize;
    String? uploadId = appState.chunkSessionFor(key);
    var received = 0;
    if (uploadId != null) {
      try {
        final st = await chunkStatus(uploadId);
        // A complete whose response was lost left a receipt on the
        // server: the upload already finished, so hand back its
        // stored result instead of sending the file again.
        if (st.state == 'done' && st.result != null) {
          await appState.clearChunkSession(key);
          onProgress(1);
          return UploadResult.fromJson(st.result!);
        }
        received = st.received;
        if (received < 0 || received > size) {
          received = 0;
          uploadId = null;
        }
      } on ApiException catch (e) {
        // Only a definitive 404 means the session is gone (1.5.0).
        // Any other failure (network blip, server busy) keeps the
        // session and fails this attempt, so the queue retry
        // resumes instead of re-uploading into a duplicate.
        if (e.statusCode == 404) {
          uploadId = null;
          received = 0;
        } else {
          rethrow;
        }
      }
    }
    if (uploadId == null) {
      final init = await chunkInit(displayName, size);
      uploadId = init.id;
      chunkSize = init.chunkSize;
      received = 0;
      await appState.saveChunkSession(key, uploadId);
    }
    final id = uploadId;
    // Hash the file once, up front: one extra local read, and the
    // digest stays correct no matter how the chunks below retry
    // or resume.
    final digest = await crypto.sha256.bind(file.openRead()).first;
    final sha256Hex =
        digest.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    onProgress(size == 0 ? 0 : received / size);
    final raf = await file.open();
    try {
      var offset = received;
      while (offset < size) {
        await raf.setPosition(offset);
        final want =
            chunkSize < size - offset ? chunkSize : size - offset;
        var bytes = await _readUpTo(raf, want);
        if (bytes.isEmpty) {
          throw const ApiException('Could not read the file to upload it.');
        }
        // Up to three attempts per chunk. After a failure the
        // server's own count decides where things really stand: a
        // chunk whose reply got lost may have landed fine, and a
        // rolled-back chunk must be re-read from the true offset.
        var attempt = 0;
        while (true) {
          attempt++;
          try {
            offset = await chunkPut(id, offset, bytes);
            break;
          } catch (e) {
            if (attempt >= 3) rethrow;
            await Future<void>.delayed(const Duration(seconds: 1));
            var truth = offset;
            try {
              truth = (await chunkStatus(id)).received;
            } catch (_) {
              // Keep the local offset and just retry the chunk.
            }
            if (truth == offset + bytes.length) {
              offset = truth;
              break;
            }
            if (truth != offset) {
              offset = truth;
              await raf.setPosition(offset);
              final again = await _readUpTo(
                  raf, chunkSize < size - offset ? chunkSize : size - offset);
              if (again.isEmpty) {
                throw const ApiException(
                    'Could not read the file to upload it.');
              }
              bytes = again;
            }
          }
        }
        onProgress(size == 0 ? 1 : offset / size);
      }
    } finally {
      await raf.close();
    }
    // If the file changed on disk mid-upload, the session no
    // longer describes it: drop the session and say so, rather
    // than letting the server save a mix of two versions.
    final nowSize = await file.length();
    final nowMtime = (await file.lastModified()).millisecondsSinceEpoch;
    if (nowSize != size || nowMtime != mtime) {
      await chunkCancel(id);
      await appState.clearChunkSession(key);
      throw const ApiException(
          'The file changed while it was uploading; add it again.');
    }
    final res = await chunkComplete(id,
        enrich: enrich,
        lyrics: lyrics,
        sort: sort,
        cueText: cueText,
        sha256: sha256Hex,
        tagOverrides: tagOverrides,
        coverB64: coverB64,
        lyricsB64: lyricsB64);
    await appState.clearChunkSession(key);
    return res;
  }

  // --- Playlists (1.4.0) --------------------------------------------

  /// Ask the server to create a Navidrome playlist from track
  /// titles/artists (an .m3u's contents, after the files themselves
  /// were uploaded). Returns how many songs Navidrome matched and
  /// which ones it could not find.
  Future<({int matched, List<String> missing})> createPlaylist(
      String name,
      List<({String title, String artist, int? duration})> songs) async {
    final r = await http
        .post(_uri('/playlists'),
            headers: {..._authHeaders, 'Content-Type': 'application/json'},
            body: jsonEncode({
              'name': name,
              'songs': [
                for (final s in songs)
                  {
                    'title': s.title,
                    'artist': s.artist,
                    if (s.duration != null) 'duration': s.duration,
                  }
              ],
            }))
        .timeout(const Duration(minutes: 5));
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    final decoded = jsonDecode(r.body);
    if (decoded is Map) {
      final missing = decoded['missing'];
      return (
        matched: (decoded['matched'] as num?)?.toInt() ?? 0,
        missing: missing is List
            ? [
                for (final m in missing)
                  if (m is Map)
                    '${m['artist'] ?? ''} - ${m['title'] ?? ''}'
                        .replaceAll(RegExp(r'^ - | - $'), '')
                  else
                    m.toString(),
              ]
            : const <String>[],
      );
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  Future<ScanResult> scanLibrary() async {
    final http.Response r;
    try {
      r = await http
          .post(_uri('/scan'), headers: _authHeaders)
          .timeout(const Duration(seconds: 30));
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map) {
        return ScanResult(
          configured: decoded['scan_configured'] == true,
          triggered: decoded['scan_triggered'] == true,
        );
      }
    } catch (_) {
      // Fall through.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// Library + upload counters for the Upload page stats card.
  Future<LibraryStats> fetchStats() async {
    final http.Response r;
    try {
      r = await http
          .get(_uri('/stats'), headers: _authHeaders)
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map) {
        final rawAt = (decoded['last_upload_at'] as num?)?.toInt();
        return LibraryStats(
          libraryFiles: (decoded['library_files'] as num?)?.toInt() ?? 0,
          uploadedTotal: (decoded['uploaded_total'] as num?)?.toInt() ?? 0,
          uploadedBytes: (decoded['uploaded_bytes'] as num?)?.toInt() ?? 0,
          // The contract says epoch; accept seconds, tolerate ms.
          lastUploadAt: rawAt == null || rawAt <= 0
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  rawAt > 100000000000 ? rawAt : rawAt * 1000),
        );
      }
    } catch (_) {
      // Fall through.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// Ask the server which of these files the library already has.
  /// Results come back in request order. A SHA-256, when the caller
  /// computed one, lets the server answer from its saved-source
  /// record instead of guessing from the filename (1.5.0).
  Future<List<DuplicateCheck>> checkDuplicates(
      List<({String name, int size, String? sha256})> items) async {
    final http.Response r;
    try {
      r = await http
          .post(
            _uri('/check'),
            headers: {'Content-Type': 'application/json', ..._authHeaders},
            body: jsonEncode({
              'items': [
                for (final i in items)
                  {
                    'name': i.name,
                    'size': i.size,
                    if (i.sha256 != null) 'sha256': i.sha256,
                  },
              ],
            }),
          )
          .timeout(const Duration(seconds: 30));
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map && decoded['results'] is List) {
        return [
          for (final e in decoded['results'] as List)
            if (e is Map)
              DuplicateCheck(
                name: (e['name'] ?? '').toString(),
                exists: e['exists'] == true,
                sameSize: e['same_size'] == true,
              ),
        ];
      }
    } catch (_) {
      // Fall through.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// Has Navidrome indexed this song yet? Used after a scan-triggered
  /// download to confirm the track is actually in the library.
  Future<LibraryMatch> inLibrary(String title, String artist) async {
    final uri = _uri('/in-library').replace(queryParameters: {
      'title': title,
      'artist': artist,
    });
    final http.Response r;
    try {
      r = await http
          .get(uri, headers: _authHeaders)
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map) {
        return LibraryMatch(
          configured: decoded['configured'] == true,
          found: decoded['found'] == true,
          matchedTitle: decoded['matched_title'] as String?,
        );
      }
    } catch (_) {
      // Fall through.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }

  /// The server's own upload log (newest first), as history entries
  /// flagged fromServer so the History page can chip them.
  /// GET /duplicates — songs that exist more than once in the
  /// library (same artist + title), biggest copy first per group.
  Future<DuplicatesResult> fetchDuplicates() async {
    final http.Response r;
    try {
      r = await http.get(_uri('/duplicates'), headers: _authHeaders);
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    return DuplicatesResult.fromJson(
        jsonDecode(r.body) as Map<String, dynamic>);
  }

  /// POST /delete — remove library files by relative path (the
  /// duplicate finder's cleanup).
  Future<DeleteFilesResult> deleteFiles(List<String> files) async {
    final http.Response r;
    try {
      r = await http.post(
        _uri('/delete'),
        headers: {
          'Content-Type': 'application/json',
          ..._authHeaders,
        },
        body: jsonEncode({'files': files}),
      );
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    return DeleteFilesResult(
      deleted: j['deleted'] is List
          ? [for (final f in j['deleted'] as List) f.toString()]
          : const [],
      errorCount: j['errors'] is List ? (j['errors'] as List).length : 0,
      scanTriggered: j['scan_triggered'] as bool? ?? false,
    );
  }

  /// POST /tracks — fetch specific tracks ("Artist - Title") via
  /// the server's search route; retries a batch's failed tracks.
  Future<UploadResult> retryTracks(
    List<String> tracks, {
    bool enrich = true,
    bool lyrics = true,
    bool sort = false,
  }) async {
    final http.Response r;
    try {
      r = await http.post(
        _uri('/tracks'),
        headers: {
          'Content-Type': 'application/json',
          ..._authHeaders,
          ..._debridHeaders,
        },
        body: jsonEncode({
          'tracks': tracks,
          'enrich': enrich,
          'lyrics': lyrics,
          'sort': sort,
        }),
      );
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    return _parseUpload(r);
  }

  Future<List<HistoryItem>> fetchRecent() async {
    final http.Response r;
    try {
      r = await http
          .get(_uri('/recent'), headers: _authHeaders)
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      throw ApiException('Could not reach the server: $e');
    }
    if (r.statusCode < 200 || r.statusCode >= 300) {
      throw ApiException(_serverMessage(r), statusCode: r.statusCode);
    }
    try {
      final decoded = jsonDecode(r.body);
      if (decoded is Map && decoded['uploads'] is List) {
        return [
          for (final e in decoded['uploads'] as List)
            if (e is Map)
              HistoryItem(
                name: (e['saved_as'] ?? '').toString(),
                source: e['source'] == 'url' ? 'URL' : 'File',
                at: DateTime.fromMillisecondsSinceEpoch(
                    ((e['at'] as num?)?.toInt() ?? 0) * 1000),
                size: (e['size'] as num?)?.toInt() ?? 0,
                scanTriggered: e['scan_triggered'] == true,
                savedAs: (e['saved_as'] ?? '').toString(),
                folder: (e['folder'] as String?) ?? '',
                fromServer: true,
              ),
        ];
      }
    } catch (_) {
      // Fall through.
    }
    throw const ApiException('The server answered with an unreadable reply.');
  }
}

// ---------------------------------------------------------------------------
// Theme — copied from Viu's visual system (sizes and shapes are theirs)
// ---------------------------------------------------------------------------

TextTheme _textTheme(Brightness brightness) {
  // Deliberately larger than the Material defaults — the same
  // readability pass as Viu. Styles stay relative so the platform
  // font-size accessibility setting scales them further.
  return const TextTheme(
    headlineMedium: TextStyle(fontSize: 27, fontWeight: FontWeight.w700),
    headlineSmall: TextStyle(fontSize: 23, fontWeight: FontWeight.w600),
    titleLarge: TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
    titleMedium: TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
    bodyLarge: TextStyle(fontSize: 18),
    bodyMedium: TextStyle(fontSize: 17),
    bodySmall: TextStyle(fontSize: 15),
    labelLarge: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
  );
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    // Inbox first (1.5.0): if this launch turns out to be a second
    // instance and the pipe forwarding loses the race, the running
    // instance still finds the paths in the inbox file.
    writeInboxPaths(parseInboundArgs(args).paths);
    // One running instance: a second launch (the Explorer verb, a
    // double-click while the app sits in the tray) forwards its
    // arguments to the instance already running and exits.
    await WindowsSingleInstance.ensureSingleInstance(
      args,
      'c12n.naviupload',
      onSecondWindow: (secondArgs) => handleInboundArgs(secondArgs),
    );
    await windowManager.ensureInitialized();
    windowManager.addListener(_shellHandler);
    trayManager.addListener(_shellHandler);
  }
  runApp(const NaviUploadApp());
  unawaited(_initShell(args));
}

/// After the first frame: load settings, then wire up the shell
/// pieces that depend on them, refresh the registry entries whose
/// stored exe path may have gone stale, and only then hand this
/// launch's own arguments to the pages (which subscribe during the
/// first build, so nothing is dropped).
Future<void> _initShell(List<String> args) async {
  await appState.boot();
  if (!Platform.isWindows) return;
  final parsed = parseInboundArgs(args);
  await windowManager.setPreventClose(true);
  trayStatus.addListener(_syncTrayTip);
  unawaited(applyTraySetting());
  unawaited(_initToasts());
  if (appState.startWithWindows) unawaited(applyStartupSetting());
  if (appState.explorerMenu) {
    unawaited(setExplorerMenuRegistration(true));
  }
  inboundShow.stream.listen((_) => unawaited(showAppWindow()));
  if (parsed.minimized && appState.trayEnabled) {
    await windowManager.hide();
  }
  handleInboundArgs(args, raise: !parsed.minimized);
  // Drain the inbox (this launch's paths, plus any a second
  // launch left behind) and keep draining: Explorer multi-select
  // bursts land here even when the pipe drops some (1.5.0).
  drainInbox();
  Timer.periodic(const Duration(seconds: 2), (_) => drainInbox());
}

class NaviUploadApp extends StatelessWidget {
  const NaviUploadApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        // Material 3 Expressive, like Viu: the expressive scheme
        // variant gives bolder, higher-energy color mappings from the
        // same accent seed, paired with large rounded shapes below.
        final light = ColorScheme.fromSeed(
          seedColor: appState.accent.seed,
          brightness: Brightness.light,
          dynamicSchemeVariant: DynamicSchemeVariant.expressive,
        );
        final dark = ColorScheme.fromSeed(
          seedColor: appState.accent.seed,
          brightness: Brightness.dark,
          dynamicSchemeVariant: DynamicSchemeVariant.expressive,
        );
        ThemeData themeFor(ColorScheme scheme, {bool isDark = false}) {
          return ThemeData(
            useMaterial3: true,
            colorScheme: scheme,
            scaffoldBackgroundColor: isDark ? const Color(0xFF0A0A0E) : null,
            textTheme: _textTheme(isDark ? Brightness.dark : Brightness.light),
            cardTheme: CardThemeData(
              elevation: 0,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24)),
              color: scheme.surfaceContainerLow,
            ),
            filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
                textStyle:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(28)),
              ),
            ),
            navigationRailTheme: NavigationRailThemeData(
              indicatorColor: scheme.primaryContainer,
              selectedIconTheme:
                  IconThemeData(color: scheme.onPrimaryContainer, size: 28),
              unselectedIconTheme: const IconThemeData(size: 26),
              selectedLabelTextStyle: const TextStyle(
                  fontSize: 14, fontWeight: FontWeight.w600),
              unselectedLabelTextStyle: const TextStyle(fontSize: 14),
            ),
          );
        }

        return MaterialApp(
          title: 'NaviUpload',
          debugShowCheckedModeBanner: false,
          themeMode: appState.themeMode,
          theme: themeFor(light),
          darkTheme: themeFor(dark, isDark: true),
          home: const HomeShell(),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// App icon (built from widgets — the album disc + upload arrow badge)
// ---------------------------------------------------------------------------

class AppIconBadge extends StatelessWidget {
  final double size;
  const AppIconBadge({super.key, this.size = 52});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: size,
            height: size,
            decoration: const BoxDecoration(
              color: Color(0xFF1890EB),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.album, color: Colors.white, size: size * 0.94),
          ),
          Positioned(
            right: -2,
            bottom: -2,
            child: Container(
              width: size * 0.44,
              height: size * 0.44,
              decoration: BoxDecoration(
                color: scheme.surface,
                shape: BoxShape.circle,
                border: Border.all(color: const Color(0xFF1890EB), width: 2),
              ),
              child: Icon(Icons.arrow_upward,
                  color: const Color(0xFF1890EB), size: size * 0.30),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Home shell: header (icon, name, connection chip) + navigation rail
// ---------------------------------------------------------------------------

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;

  static const _pages = <Widget>[
    UploadPage(),
    UrlPage(),
    HistoryPage(),
    SettingsPage(),
  ];

  Widget _connectionChip(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final String label;
    final Color dot;
    if (appState.checkingHealth) {
      label = 'Checking…';
      dot = scheme.outline;
    } else if (appState.lastHealth != null) {
      label =
          'Connected · ${thousands(appState.lastHealth!.libraryFiles)} songs';
      dot = Colors.green;
    } else if (appState.healthError != null) {
      label = 'Server unreachable';
      dot = scheme.error;
    } else {
      label = 'Not tested';
      dot = scheme.outline;
    }
    return ActionChip(
      avatar: Icon(Icons.circle, size: 12, color: dot),
      label: Text(label),
      onPressed: () => unawaited(appState.testConnection()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // The whole window is a drop target (1.4.0): files dropped on
    // any tab land in the upload queue, with a full-window hint
    // while the drag hovers.
    return DropTarget(
      onDragEntered: (_) => dragHover.value = true,
      onDragExited: (_) => dragHover.value = false,
      onDragDone: (details) {
        dragHover.value = false;
        final paths = [for (final f in details.files) f.path];
        emitInboundPaths(paths);
      },
      child: Scaffold(
        body: Stack(
          children: [
            Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 10),
                  child: Row(
                    children: [
                      const AppIconBadge(),
                const SizedBox(width: 16),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('NaviUpload', style: theme.textTheme.headlineSmall),
                    Text(
                      'for Navidrome',
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
                const Spacer(),
                _connectionChip(context),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final extended = constraints.maxWidth >= 1000;
                return Row(
                  children: [
                    NavigationRail(
                      selectedIndex: _tab,
                      onDestinationSelected: (i) =>
                          setState(() => _tab = i),
                      extended: extended,
                      labelType: extended
                          ? NavigationRailLabelType.none
                          : NavigationRailLabelType.all,
                      destinations: const [
                        NavigationRailDestination(
                          icon: Icon(Icons.upload_file_outlined),
                          selectedIcon: Icon(Icons.cloud_upload),
                          label: Text('Upload'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.link),
                          selectedIcon: Icon(Icons.link),
                          label: Text('URL'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.history),
                          selectedIcon: Icon(Icons.history),
                          label: Text('History'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.settings_outlined),
                          selectedIcon: Icon(Icons.settings),
                          label: Text('Settings'),
                        ),
                      ],
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: IndexedStack(index: _tab, children: _pages),
                    ),
                  ],
                );
              },
            ),
            ),
              ],
            ),
            ValueListenableBuilder<bool>(
              valueListenable: dragHover,
              builder: (context, hovering, _) {
                if (!hovering) return const SizedBox.shrink();
                return Positioned.fill(
                  child: IgnorePointer(
                    child: Container(
                      color: scheme.primary.withValues(alpha: 0.10),
                      alignment: Alignment.center,
                      child: Text(
                        'Drop to add to the upload queue',
                        style: theme.textTheme.headlineSmall,
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String text;
  const _SectionHeader(this.text);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 22, 4, 10),
      child: Text(text, style: theme.textTheme.titleLarge),
    );
  }
}

// ---------------------------------------------------------------------------
// Upload page: drag-and-drop zone, file picker, sequential upload queue
// ---------------------------------------------------------------------------

enum QueueStatus { queued, uploading, done, error, skipped }

class QueueItem {
  final String name;
  final String path;
  final int size;
  double progress = 0;
  QueueStatus status = QueueStatus.queued;
  String? savedAs;
  bool scanTriggered = false;
  String? message;
  // Full server reply for the done row's processing notes.
  UploadResult? result;
  // Failed upload attempts so far (one automatic retry is allowed).
  int attempts = 0;
  // The duplicate check has covered this item (1.5.0: checks run
  // in batches just before uploading, not once for the whole run).
  bool dupChecked = false;
  // Watch-folder bookkeeping (1.5.0): the seen-key to record once
  // this item actually lands, so a failed upload is retried on a
  // later scan instead of being forgotten.
  String? watchKey;
  // The library holds a different file with this exact byte size.
  bool sizeNote = false;
  // Album art / lyrics sidecars found beside the song (0.6.0);
  // the server embeds them into the uploaded file.
  String? coverPath;
  String? lyricsPath;
  // A cue sheet belonging to this file (1.4.0): the file is a
  // single-file album and the server splits it into its tracks.
  String? cueText;
  String? cueName;
  // Playlist membership (1.4.0): set when the file arrived via an
  // .m3u — after the queue, the server builds this playlist in
  // Navidrome from these titles.
  String? playlistName;
  String? playlistTitle;
  String? playlistArtist;
  int? playlistDuration;
  // Tag fixer (1.4.0): edits from the review sheet. They are NOT
  // written to this local file — the server applies them to the
  // library copy with its own tag writer after the upload lands.
  Map<String, String>? tagOverrides;
  // A replacement cover picked in the review sheet; wins over the
  // bundled sidecar cover on the server.
  String? coverOverridePath;

  QueueItem({required this.name, required this.path, required this.size});
}

enum UrlStatus { waiting, busy, done, error }

class UrlItem {
  final String url;
  UrlStatus status = UrlStatus.waiting;
  UploadResult? result;
  String? message;
  // Set a few seconds after a scan-triggered save, once the server
  // has checked whether Navidrome has indexed the track.
  String? libraryNote;

  UrlItem(this.url);
}

/// One file on its way into the queue, with everything the add
/// flow discovered about it (sidecars, cue sheet, playlist).
class _PendingAdd {
  final String path;
  final String? coverPath;
  final String? lyricsPath;
  String? cueText;
  String? cueName;
  String? playlistName;
  String? playlistTitle;
  String? playlistArtist;
  int? playlistDuration;
  // Tag fixer results, filled in by the review sheet.
  Map<String, String>? tagOverrides;
  String? coverOverridePath;
  _PendingAdd(this.path, this.coverPath, this.lyricsPath);
}

/// One line of an .m3u: a link or a (resolved, absolute) file path,
/// with the #EXTINF artist/title when the playlist carried them.
class _M3uEntry {
  final String ref;
  final String? title;
  final String? artist;
  final int? durationSeconds;
  const _M3uEntry(this.ref, {this.title, this.artist, this.durationSeconds});
  bool get isUrl => ref.startsWith('http://') || ref.startsWith('https://');
}

class _ParsedM3u {
  final String name;
  final List<_M3uEntry> entries;
  const _ParsedM3u(this.name, this.entries);
}

// ---------------------------------------------------------------------------
// Tag fixer (1.4.0): review and correct tags before a batch uploads.
// Tags are READ locally; edits are never written to the user's files.
// Each edit rides the upload as an override and the server applies it
// to the copy it saves into the library.
// ---------------------------------------------------------------------------

class _TagEdit {
  String title = '';
  String artist = '';
  String album = '';
  String year = '';
  String track = '';
  // The values as read from the file, for change detection.
  String oTitle = '';
  String oArtist = '';
  String oAlbum = '';
  String oYear = '';
  String oTrack = '';
  Uint8List? coverBytes;
  String? coverNote;
  String? coverPick;
  String? note;
  bool loaded = false;
}

class TagReviewDialog extends StatefulWidget {
  final List<_PendingAdd> files;
  const TagReviewDialog({super.key, required this.files});

  @override
  State<TagReviewDialog> createState() => _TagReviewDialogState();
}

class _TagReviewDialogState extends State<TagReviewDialog> {
  late final List<_TagEdit> _edits;
  int _index = 0;
  final _title = TextEditingController();
  final _artist = TextEditingController();
  final _album = TextEditingController();
  final _year = TextEditingController();
  final _track = TextEditingController();

  @override
  void initState() {
    super.initState();
    _edits = [for (var i = 0; i < widget.files.length; i++) _TagEdit()];
    _load(0);
    _pushCurrent();
  }

  @override
  void dispose() {
    for (final c in [_title, _artist, _album, _year, _track]) {
      c.dispose();
    }
    super.dispose();
  }

  _PendingAdd get _pending => widget.files[_index];
  _TagEdit get _edit => _edits[_index];

  /// Read one file's tags (once). A file whose tags cannot be
  /// parsed simply starts with empty fields.
  void _load(int i) {
    final edit = _edits[i];
    if (edit.loaded) return;
    edit.loaded = true;
    final pending = widget.files[i];
    try {
      final meta = readMetadata(File(pending.path), getImage: true);
      edit.title = meta.title ?? '';
      edit.artist = meta.artist ?? '';
      edit.album = meta.album ?? '';
      edit.year = meta.year?.year.toString() ?? '';
      edit.track = meta.trackNumber == null
          ? ''
          : '${meta.trackNumber}'
              '${meta.trackTotal != null ? '/${meta.trackTotal}' : ''}';
      if (meta.pictures.isNotEmpty) {
        edit.coverBytes = meta.pictures.first.bytes;
      }
    } catch (_) {
      edit.note = 'This file\'s tags could not be read.';
    }
    edit.oTitle = edit.title;
    edit.oArtist = edit.artist;
    edit.oAlbum = edit.album;
    edit.oYear = edit.year;
    edit.oTrack = edit.track;
    // No embedded art: preview the sidecar cover the server will
    // bundle with the song, if the add flow found one.
    if (edit.coverBytes == null && pending.coverPath != null) {
      try {
        edit.coverBytes = File(pending.coverPath!).readAsBytesSync();
        edit.coverNote = 'Cover from the image file beside the song.';
      } catch (_) {
        // Preview only — the upload still carries the sidecar.
      }
    }
  }

  void _saveCurrent() {
    _edit.title = _title.text;
    _edit.artist = _artist.text;
    _edit.album = _album.text;
    _edit.year = _year.text;
    _edit.track = _track.text;
  }

  void _pushCurrent() {
    _title.text = _edit.title;
    _artist.text = _edit.artist;
    _album.text = _edit.album;
    _year.text = _edit.year;
    _track.text = _edit.track;
  }

  void _goTo(int i) {
    if (i < 0 || i >= widget.files.length || i == _index) return;
    _saveCurrent();
    setState(() {
      _index = i;
      _load(i);
      _pushCurrent();
    });
  }

  Future<void> _pickCover() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['jpg', 'jpeg', 'png'],
      allowMultiple: false,
      withData: false,
    );
    if (result == null || result.files.isEmpty) return;
    final path = result.files.single.path;
    if (path == null || !mounted) return;
    try {
      final bytes = await File(path).readAsBytes();
      if (!mounted) return;
      setState(() {
        _edit.coverPick = path;
        _edit.coverBytes = bytes;
        _edit.coverNote = 'New cover: ${baseName(path)}';
      });
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('That image could not be read.')));
      }
    }
  }

  /// Album batches share artist, album and year: copy this file's
  /// three fields onto every other file in the batch.
  void _copyAlbumFieldsToAll() {
    _saveCurrent();
    for (var i = 0; i < _edits.length; i++) {
      if (i == _index) continue;
      _load(i);
      _edits[i].artist = _edit.artist;
      _edits[i].album = _edit.album;
      _edits[i].year = _edit.year;
    }
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content:
            Text('Artist, album and year copied to every file.')));
  }

  void _saveAndClose() {
    _saveCurrent();
    for (var i = 0; i < widget.files.length; i++) {
      final edit = _edits[i];
      final overrides = <String, String>{};
      void put(String key, String value, String original) {
        final v = value.trim();
        if (v.isNotEmpty && v != original) overrides[key] = v;
      }

      put('title', edit.title, edit.oTitle);
      put('artist', edit.artist, edit.oArtist);
      put('album', edit.album, edit.oAlbum);
      put('year', edit.year, edit.oYear);
      put('track', edit.track, edit.oTrack);
      widget.files[i].tagOverrides = overrides.isEmpty ? null : overrides;
      if (edit.coverPick != null) {
        widget.files[i].coverOverridePath = edit.coverPick;
      }
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final edit = _edit;
    return AlertDialog(
      title: const Text('Review tags'),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Edits apply to the copies saved into your library. '
                'Your own files are not changed.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.chevron_left),
                    onPressed: _index > 0 ? () => _goTo(_index - 1) : null,
                  ),
                  Expanded(
                    child: Text(
                      '${_index + 1} of ${widget.files.length} — '
                      '${baseName(_pending.path)}',
                      style: theme.textTheme.titleSmall,
                      textAlign: TextAlign.center,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.chevron_right),
                    onPressed: _index < widget.files.length - 1
                        ? () => _goTo(_index + 1)
                        : null,
                  ),
                ],
              ),
              if (edit.note != null) ...[
                const SizedBox(height: 4),
                Text(edit.note!,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.error)),
              ],
              const SizedBox(height: 8),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 128,
                    height: 128,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      color: theme.colorScheme.surfaceContainerHighest,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: edit.coverBytes != null
                        ? Image.memory(edit.coverBytes!, fit: BoxFit.cover)
                        : const Icon(Icons.album, size: 48),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.image),
                          label: const Text('Replace cover…'),
                          onPressed: _pickCover,
                        ),
                        if (edit.coverNote != null) ...[
                          const SizedBox(height: 6),
                          Text(edit.coverNote!,
                              style: theme.textTheme.bodySmall),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _title,
                decoration: const InputDecoration(
                    labelText: 'Title', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _artist,
                decoration: const InputDecoration(
                    labelText: 'Artist', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _album,
                decoration: const InputDecoration(
                    labelText: 'Album', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _year,
                      decoration: const InputDecoration(
                          labelText: 'Year', border: OutlineInputBorder()),
                      keyboardType: TextInputType.number,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _track,
                      decoration: const InputDecoration(
                          labelText: 'Track (e.g. 3 or 3/12)',
                          border: OutlineInputBorder()),
                    ),
                  ),
                ],
              ),
              if (widget.files.length > 1) ...[
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    icon: const Icon(Icons.copy_all),
                    label: const Text(
                        'Copy artist, album and year to every file'),
                    onPressed: _copyAlbumFieldsToAll,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _saveAndClose,
          child: const Text('Save & upload'),
        ),
      ],
    );
  }
}

class UploadPage extends StatefulWidget {
  const UploadPage({super.key});

  @override
  State<UploadPage> createState() => _UploadPageState();
}

class _UploadPageState extends State<UploadPage> {
  final List<QueueItem> _queue = [];
  bool _processing = false;
  bool _paused = false;

  // Library stats card state.
  LibraryStats? _stats;
  String? _statsError;
  bool _scanBusy = false;
  String? _scanOutcome;

  // Adds arriving from outside the page (Explorer menu, second
  // launch, whole-window drops, the watch folder) are serialised
  // through this chain: two _addPaths runs must never interleave,
  // or their duplicate detection races.
  Future<void> _addsChain = Future<void>.value();
  StreamSubscription<List<String>>? _inboundSub;

  // Watch folder (1.4.0): poll timer + change events, and the sizes
  // seen last poll (a file is handed over only once its size has
  // been identical across two polls — never mid-copy).
  Timer? _watchTimer;
  StreamSubscription<FileSystemEvent>? _watchSub;
  final Map<String, ({int size, int mtimeMs, DateTime since})>
      _watchCandidates = {};
  bool _watchScanning = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadStatsWhenReady());
    _inboundSub = inboundPaths.stream.listen((paths) {
      if (paths.isNotEmpty) unawaited(_addPaths(paths));
    });
    for (final pending in takePendingInboundPaths()) {
      unawaited(_addPaths(pending));
    }
    _watchSignature =
        '${appState.watchFolderEnabled}|${appState.watchFolderPath}';
    appState.addListener(_onAppStateChanged);
    _startWatchFolder();
  }

  @override
  void dispose() {
    appState.removeListener(_onAppStateChanged);
    _inboundSub?.cancel();
    _watchTimer?.cancel();
    _watchSub?.cancel();
    super.dispose();
  }

  String _watchSignature = '';

  void _onAppStateChanged() {
    final sig =
        '${appState.watchFolderEnabled}|${appState.watchFolderPath}';
    if (sig != _watchSignature) {
      _watchSignature = sig;
      _startWatchFolder();
    }
  }

  // --- Watch folder --------------------------------------------------

  void _startWatchFolder() {
    _watchTimer?.cancel();
    _watchSub?.cancel();
    _watchCandidates.clear();
    if (!appState.watchFolderEnabled || appState.watchFolderPath.isEmpty) {
      return;
    }
    final dir = Directory(appState.watchFolderPath);
    // The periodic rescan is the reliable spine (it also covers
    // network drives, where change events are spotty); the watcher
    // just makes local drops feel instant.
    _watchTimer =
        Timer.periodic(const Duration(seconds: 10), (_) => _scanWatchFolder());
    try {
      _watchSub = dir.watch(recursive: true).listen(
            (_) => _scanWatchFolder(),
            onError: (_) {},
          );
    } catch (_) {
      // Poll-only is fine.
    }
    unawaited(_scanWatchFolder());
  }

  Future<void> _scanWatchFolder() async {
    if (_watchScanning || !mounted) return;
    if (!appState.watchFolderEnabled || appState.watchFolderPath.isEmpty) {
      return;
    }
    _watchScanning = true;
    try {
      final dir = Directory(appState.watchFolderPath);
      if (!await dir.exists()) return;
      final found = <({String path, int size, int mtimeMs, String key})>[];
      final sidecars = <String>[];
      for (final entity in await _listFilesRecursive(dir.path)) {
        final name = _basename(entity.path);
        final ext = _extOf(name);
        if (_imageExtensions.contains(ext) ||
            _lyricsExtensions.contains(ext)) {
          sidecars.add(entity.path);
          continue;
        }
        if (!(_queueable(name) ||
            ext == 'm3u' ||
            ext == 'm3u8' ||
            ext == 'cue')) {
          continue;
        }
        final stat = await entity.stat();
        found.add((
          path: entity.path,
          size: stat.size,
          mtimeMs: stat.modified.millisecondsSinceEpoch,
          key:
              '${entity.path}|${stat.size}|${stat.modified.millisecondsSinceEpoch}',
        ));
      }
      // The first time a folder is watched, what is already in it
      // is baselined: marked seen, NOT uploaded. Turning the watch
      // on must never surprise-upload an existing collection; only
      // files that arrive afterwards upload.
      if (!appState.watchBaselined.contains(appState.watchFolderPath)) {
        await appState.baselineWatchFolder(
            appState.watchFolderPath, {for (final f in found) f.key});
        _watchCandidates.clear();
        return;
      }
      final ready = <String>[];
      final readyKeys = <String, String>{};
      final seenNow = <String>{};
      final now = DateTime.now();
      for (final f in found) {
        seenNow.add(f.path);
        if (appState.watchSeen.contains(f.key)) continue;
        // Already queued from an earlier scan: its watchKey marks
        // it seen when it lands; do not queue it twice.
        if (_queue.any((q) =>
            q.watchKey == f.key &&
            q.status != QueueStatus.error)) {
          continue;
        }
        final candidate = _watchCandidates[f.path];
        if (candidate != null &&
            candidate.size == f.size &&
            candidate.mtimeMs == f.mtimeMs &&
            now.difference(candidate.since) >=
                const Duration(seconds: 10)) {
          // Stable in size AND modified time for 10+ seconds
          // (1.5.0): a download that reserves its full size first
          // used to upload as an all-zero song.
          ready.add(f.path);
          readyKeys[_normPathKey(f.path)] = f.key;
          _watchCandidates.remove(f.path);
        } else if (candidate == null ||
            candidate.size != f.size ||
            candidate.mtimeMs != f.mtimeMs) {
          _watchCandidates[f.path] =
              (size: f.size, mtimeMs: f.mtimeMs, since: now);
        }
      }
      _watchCandidates.removeWhere((path, _) => !seenNow.contains(path));
      if (ready.isNotEmpty && mounted) {
        // Covers and lyrics beside the ready songs ride along
        // (1.5.0); _addPaths harvests them as sidecars.
        final readyDirs = {for (final p in ready) _parentDir(p)};
        final extras = [
          for (final p in sidecars)
            if (readyDirs.contains(_parentDir(p))) p,
        ];
        // NOT marked seen here (1.5.0): the queue item carries the
        // key and records it only once the upload lands, so a
        // server outage no longer loses files forever. Playlist
        // and cue files are the exception: they are instructions,
        // and leaving them unseen would rebuild the playlist on
        // every poll.
        await _addPaths([...ready, ...extras], watchKeys: readyKeys);
        final instructionKeys = <String>{
          for (final p in ready)
            if (_extOf(_basename(p)) == 'm3u' ||
                _extOf(_basename(p)) == 'm3u8' ||
                _extOf(_basename(p)) == 'cue')
              readyKeys[_normPathKey(p)]!,
        };
        if (instructionKeys.isNotEmpty) {
          await appState.markWatchSeen(instructionKeys);
        }
      }
    } catch (_) {
      // A vanished or unreadable watch folder just skips this poll.
    } finally {
      _watchScanning = false;
    }
  }

  Future<void> _loadStatsWhenReady() async {
    // The page is built before AppState.boot() lands; wait for the
    // saved server/token before asking the server for numbers.
    while (!appState.booted) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!mounted) return;
    }
    await _loadStats();
  }

  Future<void> _loadStats() async {
    try {
      final s = await appState.api.fetchStats();
      if (!mounted) return;
      setState(() {
        _stats = s;
        _statsError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _statsError =
            'Could not load library stats — check the server in Settings.';
      });
    }
  }

  Future<void> _refreshLibrary() async {
    if (_scanBusy) return;
    setState(() {
      _scanBusy = true;
      _scanOutcome = null;
    });
    try {
      final res = await appState.api.scanLibrary();
      if (!mounted) return;
      final String outcome;
      if (res.triggered) {
        outcome =
            'Refresh triggered — new songs appear in Navidrome within seconds.';
      } else if (res.configured) {
        outcome =
            'Navidrome did not accept the refresh this time. Try again in a moment.';
      } else {
        outcome = 'Instant refresh is not set up on the server yet '
            '(it needs the Navidrome login in the server config). '
            'Uploads still appear after Navidrome\'s own scheduled scan.';
      }
      setState(() {
        _scanOutcome = outcome;
        _scanBusy = false;
      });
      if (res.triggered) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (mounted) await _loadStats();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _scanOutcome = e.toString();
        _scanBusy = false;
      });
    }
  }

  int get _waitingCount =>
      _queue.where((q) => q.status == QueueStatus.queued).length;

  int get _failedCount =>
      _queue.where((q) => q.status == QueueStatus.error).length;

  void _snack(String text) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  void _enqueue(String name, String path, int size,
      {String? coverPath,
      String? lyricsPath,
      String? cueText,
      String? cueName,
      String? playlistName,
      String? playlistTitle,
      String? playlistArtist,
      int? playlistDuration,
      Map<String, String>? tagOverrides,
      String? coverOverridePath,
      String? watchKey}) {
    _queue.add(QueueItem(name: name, path: path, size: size)
      ..watchKey = watchKey
      ..coverPath = coverPath
      ..lyricsPath = lyricsPath
      ..cueText = cueText
      ..cueName = cueName
      ..playlistName = playlistName
      ..playlistTitle = playlistTitle
      ..playlistArtist = playlistArtist
      ..playlistDuration = playlistDuration
      ..tagOverrides = tagOverrides
      ..coverOverridePath = coverOverridePath);
  }

  Future<void> _pickFiles() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: [...kAudioExtensions, 'zip', 'm3u', 'm3u8', 'cue'],
      allowMultiple: true,
      withData: false,
    );
    if (result == null || !mounted) return;
    // Through _addPaths (1.4.0), like drops and the picker before it:
    // sidecars, cue sheets and playlists all resolve in one place,
    // and picking still starts the upload automatically (0.5.1).
    await _addPaths([
      for (final f in result.files)
        if (f.path != null) f.path!,
    ]);
  }

  String _basename(String p) {
    final parts =
        p.replaceAll('\\', '/').split('/').where((s) => s.isNotEmpty).toList();
    return parts.isEmpty ? p : parts.last;
  }

  String _extOf(String name) =>
      name.contains('.') ? name.split('.').last.toLowerCase() : '';

  int _sizeOf(String path) {
    try {
      return File(path).lengthSync();
    } catch (_) {
      return 0;
    }
  }

  static const _imageExtensions = {'jpg', 'jpeg', 'png'};
  static const _lyricsExtensions = {'lrc', 'txt'};
  static const _coverNames = {
    'cover', 'folder', 'front', 'album', 'albumart', 'artwork'
  };

  String _parentDir(String p) {
    final norm = p.replaceAll('\\', '/');
    final idx = norm.lastIndexOf('/');
    return idx <= 0 ? '' : norm.substring(0, idx);
  }

  String _stemOf(String name) {
    final idx = name.lastIndexOf('.');
    return (idx > 0 ? name.substring(0, idx) : name).toLowerCase();
  }

  bool _queueable(String name) {
    final ext = _extOf(name);
    return kAudioExtensions.contains(ext) || ext == 'zip';
  }

  /// Serialised entry to _addPathsInner: adds can arrive from the
  /// picker, drops, Explorer, a second launch and the watch folder
  /// at the same time, and two runs must never interleave.
  Future<void> _addPaths(List<String> paths,
      {Map<String, String> watchKeys = const {}}) {
    final run =
        _addsChain.then((_) => _addPathsInner(paths, watchKeys: watchKeys));
    _addsChain = run.catchError((_) {});
    return run;
  }

  /// Add files — folders since 0.5.2, ZIPs and sidecars since
  /// 0.6.0: a folder expands recursively to every audio file and
  /// ZIP inside it, in path order, so dropping an album folder
  /// queues the whole album. A ZIP is queued whole (the server
  /// unpacks it). Album art and lyrics files sitting beside a song
  /// ride along as its sidecars: a folder's cover.jpg / folder.jpg
  /// goes with each of its songs, and a .lrc sharing a song's name
  /// goes with that song. Files already queued aren't added twice.
  /// 1.4.0: a .cue beside a song marks it for server-side splitting,
  /// and an .m3u expands to its files, tagged with their playlist.
  /// Path identity for duplicate detection (1.5.0): folder listings
  /// give backslash paths, .m3u entries resolve to forward slashes,
  /// and Windows is case-insensitive — comparing raw strings queued
  /// every song in a folder-with-playlist twice.
  String _normPathKey(String p) =>
      p.replaceAll('/', '\\').toLowerCase();

  /// Recursive listing that tolerates unreadable subfolders
  /// (1.5.0): one locked directory used to end the whole listing
  /// silently, dropping every file after it.
  Future<List<File>> _listFilesRecursive(String dirPath) async {
    final out = <File>[];
    final stack = <String>[dirPath];
    while (stack.isNotEmpty) {
      final current = stack.removeLast();
      try {
        await for (final entity in Directory(current).list(
            recursive: false, followLinks: false)) {
          if (entity is File) {
            out.add(entity);
          } else if (entity is Directory) {
            stack.add(entity.path);
          }
        }
      } catch (_) {
        // Unreadable folder: skip it, keep the rest.
      }
    }
    return out;
  }

  Future<void> _addPathsInner(List<String> paths,
      {Map<String, String> watchKeys = const {}}) async {
    final seen = _queue.map((q) => _normPathKey(q.path)).toSet();
    final songs = <String>[];
    final imagesByDir = <String, List<String>>{};
    final lyricsByKey = <String, List<String>>{};
    final cuesByKey = <String, String>{};
    final playlistFiles = <String>[];
    var skipped = 0;
    var emptyFolders = 0;

    void harvest(String filePath) {
      final name = _basename(filePath);
      final ext = _extOf(name);
      final dir = _parentDir(filePath);
      if (_queueable(name)) {
        songs.add(filePath);
      } else if (_imageExtensions.contains(ext)) {
        imagesByDir.putIfAbsent(dir, () => []).add(filePath);
      } else if (_lyricsExtensions.contains(ext)) {
        lyricsByKey.putIfAbsent('$dir|${_stemOf(name)}', () => []).add(filePath);
      } else if (ext == 'cue') {
        cuesByKey['$dir|${_stemOf(name)}'] = filePath;
      } else if (ext == 'm3u' || ext == 'm3u8') {
        playlistFiles.add(filePath);
      }
    }

    for (final path in paths) {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.directory) {
        final before = songs.length;
        for (final entity in await _listFilesRecursive(path)) {
          harvest(entity.path);
        }
        if (songs.length == before) emptyFolders++;
      } else if (type == FileSystemEntityType.file) {
        final ext = _extOf(_basename(path));
        if (_queueable(_basename(path)) ||
            _imageExtensions.contains(ext) ||
            _lyricsExtensions.contains(ext) ||
            ext == 'cue' ||
            ext == 'm3u' ||
            ext == 'm3u8') {
          harvest(path);
        } else {
          skipped++;
        }
      }
    }

    songs.sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    String? coverFor(String dir) {
      final images = imagesByDir[dir];
      if (images == null || images.isEmpty) return null;
      final sorted = [...images]
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
      for (final img in sorted) {
        if (_coverNames.contains(_stemOf(_basename(img)))) return img;
      }
      return sorted.first;
    }

    final found = <_PendingAdd>[];
    for (final p in songs) {
      if (!seen.add(_normPathKey(p))) continue;
      String? cover;
      String? lyr;
      if (_extOf(_basename(p)) != 'zip') {
        final dir = _parentDir(p);
        cover = coverFor(dir);
        final candidates = lyricsByKey['$dir|${_stemOf(_basename(p))}'];
        if (candidates != null && candidates.isNotEmpty) {
          lyr = candidates.firstWhere(
              (c) => _extOf(_basename(c)) == 'lrc',
              orElse: () => candidates.first);
        }
      }
      found.add(_PendingAdd(p, cover, lyr));
    }

    // Playlists (1.4.0): an .m3u expands to its local files, each
    // tagged with the playlist so the server can rebuild it in
    // Navidrome once the songs are in. Links inside a playlist are
    // handed to the URL page instead — the file queue cannot fetch
    // them itself.
    final playlistUrls = <String>[];
    var playlistMissing = 0;
    for (final m3uPath in playlistFiles) {
      final parsed = await _parseM3uFile(m3uPath);
      if (parsed == null) continue;
      for (final entry in parsed.entries) {
        if (entry.isUrl) {
          playlistUrls.add(entry.ref);
          continue;
        }
        if (!seen.add(_normPathKey(entry.ref))) {
          // Already queued (the folder listing beat the playlist
          // to it): attach the playlist membership instead of
          // dropping it, or the playlist never gets built (1.5.0).
          final key = _normPathKey(entry.ref);
          for (final item in found) {
            if (_normPathKey(item.path) == key &&
                item.playlistName == null) {
              item.playlistName = parsed.name;
              item.playlistTitle = entry.title;
              item.playlistArtist = entry.artist;
              item.playlistDuration = entry.durationSeconds;
            }
          }
          for (final q in _queue) {
            if (_normPathKey(q.path) == key && q.playlistName == null) {
              q.playlistName = parsed.name;
              q.playlistTitle = entry.title;
              q.playlistArtist = entry.artist;
              q.playlistDuration = entry.durationSeconds;
            }
          }
          continue;
        }
        if (!File(entry.ref).existsSync()) {
          playlistMissing++;
          continue;
        }
        found.add(_PendingAdd(entry.ref, coverFor(_parentDir(entry.ref)), null)
          ..playlistName = parsed.name
          ..playlistTitle = entry.title
          ..playlistArtist = entry.artist
          ..playlistDuration = entry.durationSeconds);
      }
    }
    emitInboundUrls(playlistUrls);

    // Cue sheets (1.4.0): a .cue sharing a song's name marks that
    // song as a single-file album the server will split. A lone cue
    // in a folder with exactly one song pairs with it even when the
    // names differ.
    for (final item in found) {
      if (_extOf(_basename(item.path)) == 'zip') continue;
      final cuePath =
          cuesByKey['${_parentDir(item.path)}|${_stemOf(_basename(item.path))}'];
      if (cuePath != null) {
        item.cueName = _basename(cuePath);
        item.cueText = await _readCueText(cuePath);
      }
    }
    if (found.length == 1 && found.single.cueText == null) {
      for (final cuePath in cuesByKey.values) {
        if (_parentDir(cuePath) == _parentDir(found.single.path)) {
          found.single.cueName = _basename(cuePath);
          found.single.cueText = await _readCueText(cuePath);
          break;
        }
      }
    }

    if (!mounted) return;

    // Tag fixer (1.4.0): with "Review tags before uploading" on,
    // the batch waits here while the user checks and fixes tags.
    if (found.isNotEmpty && appState.reviewTags) {
      final proceed = await _reviewTags(found);
      if (!proceed || !mounted) return;
    }

    if (found.isNotEmpty) {
      setState(() {
        for (final item in found) {
          _enqueue(_basename(item.path), item.path, _sizeOf(item.path),
              coverPath: item.coverPath,
              lyricsPath: item.lyricsPath,
              cueText: item.cueText,
              cueName: item.cueName,
              playlistName: item.playlistName,
              playlistTitle: item.playlistTitle,
              playlistArtist: item.playlistArtist,
              playlistDuration: item.playlistDuration,
              tagOverrides: item.tagOverrides,
              coverOverridePath: item.coverOverridePath,
              watchKey: watchKeys[_normPathKey(item.path)]);
        }
      });
    }
    if (skipped > 0) {
      _snack(skipped == 1
          ? 'Skipped 1 non-audio file.'
          : 'Skipped $skipped non-audio files.');
    } else if (playlistMissing > 0) {
      _snack(playlistMissing == 1
          ? '1 playlist entry points at a file that does not exist.'
          : '$playlistMissing playlist entries point at files that '
              'do not exist.');
    } else if (found.isEmpty && emptyFolders > 0) {
      _snack(emptyFolders == 1
          ? 'That folder contains no audio files.'
          : 'Those folders contain no audio files.');
    }
    // Added files start uploading right away (0.5.1).
    if (found.isNotEmpty) _runQueue();
  }

  // --- Playlists and cue sheets --------------------------------------

  Future<String?> _readCueText(String cuePath) async {
    try {
      final bytes = await File(cuePath).readAsBytes();
      try {
        return utf8.decode(bytes);
      } catch (_) {
        return latin1.decode(bytes);
      }
    } catch (_) {
      return null;
    }
  }

  /// Parse an .m3u/.m3u8: #EXTINF gives artist/title per entry,
  /// #PLAYLIST names the list, entries are links or file paths
  /// (absolute, relative to the playlist, or file:// URLs).
  Future<_ParsedM3u?> _parseM3uFile(String m3uPath) async {
    String text;
    try {
      final bytes = await File(m3uPath).readAsBytes();
      try {
        text = utf8.decode(bytes);
      } catch (_) {
        text = latin1.decode(bytes);
      }
    } catch (_) {
      return null;
    }
    final base = _basename(m3uPath);
    var name = base.contains('.')
        ? base.substring(0, base.lastIndexOf('.'))
        : base;
    final entries = <_M3uEntry>[];
    String? pendingTitle;
    String? pendingArtist;
    int? pendingDuration;
    for (final raw in text.split(RegExp(r'\r\n|\r|\n'))) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final upper = line.toUpperCase();
      if (line.startsWith('#')) {
        if (upper.startsWith('#PLAYLIST:')) {
          final v = line.substring(10).trim();
          if (v.isNotEmpty) name = v;
        } else if (upper.startsWith('#EXTINF:')) {
          final comma = line.indexOf(',');
          if (comma >= 0) {
            // "#EXTINF:213,Artist - Title": the seconds before the
            // comma disambiguate same-title songs server-side.
            final secs = int.tryParse(line.substring(8, comma).trim());
            pendingDuration = (secs != null && secs > 0) ? secs : null;
            final info = line.substring(comma + 1).trim();
            final dash = info.indexOf(' - ');
            if (dash > 0) {
              pendingArtist = info.substring(0, dash).trim();
              pendingTitle = info.substring(dash + 3).trim();
            } else if (info.isNotEmpty) {
              pendingTitle = info;
            }
          }
        }
        continue;
      }
      entries.add(_M3uEntry(line,
          title: pendingTitle,
          artist: pendingArtist,
          durationSeconds: pendingDuration));
      pendingTitle = null;
      pendingArtist = null;
      pendingDuration = null;
    }
    final dir = _parentDir(m3uPath);
    final resolved = <_M3uEntry>[];
    for (final e in entries) {
      if (e.isUrl) {
        resolved.add(e);
        continue;
      }
      var ref = e.ref;
      if (ref.toLowerCase().startsWith('file://')) {
        try {
          ref = Uri.parse(ref).toFilePath();
        } catch (_) {
          continue;
        }
      }
      ref = ref.replaceAll('\\', '/');
      final abs = RegExp(r'^([a-zA-Z]:/|//|/)').hasMatch(ref)
          ? ref
          : '$dir/$ref';
      resolved.add(_M3uEntry(abs,
          title: e.title,
          artist: e.artist,
          durationSeconds: e.durationSeconds));
    }
    return _ParsedM3u(name, resolved);
  }

  // --- Tag fixer -------------------------------------------------------

  /// Show the tag review sheet for a batch; true when the user
  /// chose "Save & upload" (the edits land on the pending adds and
  /// the server applies them to the library copies — the user's
  /// own files are never rewritten), false when they cancelled
  /// the whole batch.
  Future<bool> _reviewTags(List<_PendingAdd> found) async {
    final songs = [
      for (final f in found)
        if (_extOf(_basename(f.path)) != 'zip') f,
    ];
    if (songs.isEmpty) return true;
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => TagReviewDialog(files: songs),
    );
    return result ?? false;
  }

  Future<void> _pickFolder() async {
    final dir = await FilePicker.platform.getDirectoryPath();
    if (dir == null || !mounted) return;
    await _addPaths([dir]);
  }

  /// Start (or restart) the queue run: duplicate-check everything
  /// waiting, upload sequentially, then give each failure one
  /// automatic second chance.
  /// Duplicate-check queued items in batches of 200, just before
  /// they upload (1.5.0): the old once-per-run check silently
  /// covered only the server's first 200 answers, and files added
  /// mid-run were never checked at all. Files up to 64 MB are
  /// hashed so the server can answer from its saved-source record.
  Future<void> _checkQueuedDuplicates() async {
    if (!appState.skipDuplicates) return;
    final waiting = _queue
        .where((q) => q.status == QueueStatus.queued && !q.dupChecked)
        .toList();
    for (var start = 0; start < waiting.length; start += 200) {
      final batch = waiting.sublist(
          start,
          start + 200 > waiting.length ? waiting.length : start + 200);
      try {
        final items = <({String name, int size, String? sha256})>[];
        for (final q in batch) {
          String? sha;
          if (q.size > 0 && q.size <= 64 * 1024 * 1024) {
            try {
              final digest =
                  await crypto.sha256.bind(File(q.path).openRead()).first;
              sha = digest.bytes
                  .map((b) => b.toRadixString(16).padLeft(2, '0'))
                  .join();
            } catch (_) {
              sha = null;
            }
          }
          items.add((name: q.name, size: q.size, sha256: sha));
        }
        final checks = await appState.api.checkDuplicates(items);
        if (!mounted) return;
        setState(() {
          for (var i = 0; i < batch.length && i < checks.length; i++) {
            batch[i].dupChecked = true;
            if (checks[i].exists) {
              batch[i].status = QueueStatus.skipped;
              _markWatchSeenFor(batch[i]);
            } else if (checks[i].sameSize) {
              batch[i].sizeNote = true;
            }
          }
        });
      } catch (_) {
        // A failed duplicate check must never block uploads; mark
        // the batch checked so a dead server is not hammered.
        for (final q in batch) {
          q.dupChecked = true;
        }
      }
    }
  }

  void _markWatchSeenFor(QueueItem item) {
    final key = item.watchKey;
    if (key != null) {
      item.watchKey = null;
      unawaited(appState.markWatchSeen({key}));
    }
  }

  Future<void> _runQueue() async {
    if (_processing) return;
    _processing = true;
    _paused = false;
    if (mounted) setState(() {});
    try {
      // Re-check the server's features before each run (1.5.0):
      // they used to be read once at launch, so starting the app
      // before the network was up disabled chunked uploads and
      // cue splitting for the whole session.
      unawaited(appState.testConnection());
      await _drainQueue();
      final failed = _queue
          .where((q) => q.status == QueueStatus.error && q.attempts <= 1)
          .toList();
      if (failed.isNotEmpty) {
        if (mounted) {
          setState(() {
            for (final q in failed) {
              q.status = QueueStatus.queued;
              q.message = null;
            }
          });
        }
        await _drainQueue();
      }
      await _finishPlaylists();
    } finally {
      _processing = false;
      _paused = false;
      if (mounted) setState(() {});
      unawaited(_loadStats());
      _reportRunFinished();
      // Files added while playlists were being built used to stay
      // "Waiting" forever (1.5.0): their _runQueue call bounced
      // off _processing. Restart if anything is still queued.
      if (_queue.any((q) => q.status == QueueStatus.queued)) {
        unawaited(_runQueue());
      }
    }
  }

  String _stemDisplay(String name) {
    final idx = name.lastIndexOf('.');
    return idx > 0 ? name.substring(0, idx) : name;
  }

  /// Live mirror of the run for the tray tooltip and the taskbar
  /// progress bar (counts include earlier runs still in the list,
  /// so the fraction stays honest as items accumulate).
  void _updateRunProgress() {
    final finished = _queue
        .where((q) =>
            q.status == QueueStatus.done || q.status == QueueStatus.error)
        .length;
    final total =
        _queue.where((q) => q.status != QueueStatus.skipped).length;
    if (total > 0) {
      trayStatus.value = 'NaviUpload — $finished of $total files done';
      unawaited(setTaskbarProgress(finished, total));
    }
  }

  void _reportRunFinished() {
    final done = _queue.where((q) => q.status == QueueStatus.done).length;
    final failed = _queue.where((q) => q.status == QueueStatus.error).length;
    trayStatus.value = failed > 0
        ? 'NaviUpload — $done uploaded, $failed failed'
        : 'NaviUpload — $done uploaded';
    unawaited(resetTaskbarProgress());
    if (done + failed > 0) {
      unawaited(showUploadToast(done: done, failed: failed));
    }
  }

  /// After a queue run: for every playlist whose files landed, ask
  /// the server to build it in Navidrome. A playlist is attempted
  /// once — its tags are cleared either way, so a later run of plain
  /// files never rebuilds it.
  Future<void> _finishPlaylists() async {
    final byName = <String, List<QueueItem>>{};
    for (final q in _queue) {
      if (q.playlistName != null) {
        byName.putIfAbsent(q.playlistName!, () => []).add(q);
      }
    }
    for (final entry in byName.entries) {
      final items = entry.value;
      // Done AND skipped (already in the library) songs belong in
      // the playlist (1.5.0): sending only newly uploaded songs
      // replaced the whole Navidrome playlist with that subset.
      final landed = items
          .where((q) =>
              q.status == QueueStatus.done ||
              q.status == QueueStatus.skipped)
          .toList();
      final failed =
          items.where((q) => q.status == QueueStatus.error).length;
      if (failed > 0) {
        // Never replace a playlist with a partial list. Tags stay
        // on the items so a retry rebuilds it whole.
        if (mounted) {
          _snack('Playlist "${entry.key}" was not updated: '
              '$failed file(s) failed to upload.');
        }
        continue;
      }
      for (final q in items) {
        q.playlistName = null;
      }
      if (landed.isEmpty) continue;
      final songs = <({String title, String artist, int? duration})>[
        for (final q in landed)
          (
            title: q.playlistTitle ??
                q.result?.matchedTitle ??
                _stemDisplay(q.name),
            artist: q.playlistArtist ?? q.result?.artist ?? '',
            duration: q.playlistDuration,
          ),
      ];
      try {
        await appState.api.scanLibrary();
        final res = await appState.api.createPlaylist(entry.key, songs);
        if (mounted) {
          _snack(res.missing.isEmpty
              ? 'Playlist "${entry.key}" created in Navidrome '
                  '(${res.matched} songs).'
              : 'Playlist "${entry.key}" created with ${res.matched} '
                  'songs; ${res.missing.length} could not be found in '
                  'Navidrome yet.');
        }
        appState.addHistory(HistoryItem(
          name: entry.key,
          source: 'Playlist',
          at: DateTime.now(),
          size: 0,
          scanTriggered: true,
          savedAs: entry.key,
          folder: '',
        ));
      } catch (e) {
        if (mounted) {
          _snack('Playlist "${entry.key}" was not created: $e');
        }
      }
    }
  }

  /// Manual retry: failed items get a fresh attempt budget.
  void _retryFailed() {
    if (_processing) return;
    setState(() {
      for (final q in _queue) {
        if (q.status == QueueStatus.error) {
          q.attempts = 0;
          q.status = QueueStatus.queued;
          q.message = null;
        }
      }
    });
    unawaited(_runQueue());
  }

  /// Read a sidecar file as base64 for the chunked complete call.
  /// Null when there is no sidecar — or when it is too big for the
  /// server's sidecar cap, in which case the caller keeps the file
  /// on the classic multipart path instead.
  Future<String?> _sidecarB64(String? path) async {
    if (path == null) return null;
    try {
      final f = File(path);
      final len = await f.length();
      if (len <= 0 || len > 4 * 1024 * 1024) return null;
      return base64Encode(await f.readAsBytes());
    } catch (_) {
      return null;
    }
  }

  /// Upload every queued item, one at a time, honouring pause.
  Future<void> _drainQueue() async {
    while (true) {
      while (_paused) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        if (!mounted) return;
      }
      await _checkQueuedDuplicates();
      if (!mounted) return;
      QueueItem? next;
      for (final q in _queue) {
        if (q.status == QueueStatus.queued) {
          next = q;
          break;
        }
      }
      if (next == null) break;
      final item = next;
      if (mounted) {
        setState(() {
          item.status = QueueStatus.uploading;
          item.progress = 0;
        });
      }
      try {
        // Chunked uploads (1.4.0) when the server offers them: cue
        // albums must (the cue sheet rides the complete call), big
        // files should (they resume instead of restarting), and a
        // file with tag-fixer edits should (its overrides and any
        // sidecars ride the complete call as base64). Sidecars too
        // big for that stay on the classic multipart path — except
        // cue albums (1.5.0): an oversize cover is dropped rather
        // than uploading the album unsplit, and a server without
        // cue support fails the item instead of saving it whole.
        final coverSource = item.coverOverridePath ?? item.coverPath;
        String? coverB64;
        String? lyricsB64;
        var sidecarsFit = true;
        if (appState.serverChunked) {
          coverB64 = await _sidecarB64(coverSource);
          lyricsB64 = await _sidecarB64(item.lyricsPath);
          sidecarsFit = (coverSource == null || coverB64 != null) &&
              (item.lyricsPath == null || lyricsB64 != null);
        }
        if (item.cueText != null &&
            !(appState.serverChunked && appState.serverCue)) {
          throw const ApiException(
              'The server does not offer cue splitting right now; '
              'the album was not uploaded unsplit. Check the '
              'connection in Settings and retry.');
        }
        final useChunked = appState.serverChunked &&
            (item.cueText != null ||
                (sidecarsFit &&
                    (item.size >= 4 * 1024 * 1024 ||
                        item.tagOverrides != null)));
        final res = useChunked
            ? await appState.api.uploadFileChunked(
                File(item.path),
                item.name,
                enrich: appState.enrichFiles,
                lyrics: appState.embedLyrics,
                sort: appState.sortFolders,
                cueText: item.cueText,
                tagOverrides: item.tagOverrides,
                coverB64: coverB64,
                lyricsB64: lyricsB64,
                onProgress: (p) {
                  if (mounted) {
                    setState(() => item.progress = p);
                  }
                },
              )
            : await appState.api.uploadFile(
                File(item.path),
                item.name,
                enrich: appState.enrichFiles,
                lyrics: appState.embedLyrics,
                sort: appState.sortFolders,
                cover: coverSource == null ? null : File(coverSource),
                lyricsFile:
                    item.lyricsPath == null ? null : File(item.lyricsPath!),
                tagOverrides: item.tagOverrides,
                onProgress: (p) {
                  if (mounted) {
                    setState(() => item.progress = p);
                  }
                },
              );
        if (mounted) {
          setState(() {
            item.status = QueueStatus.done;
            item.progress = 1;
            item.savedAs = res.savedAs;
            item.scanTriggered = res.scanTriggered;
            item.result = res;
          });
        }
        _markWatchSeenFor(item);
        appState.addHistory(HistoryItem(
          name: res.savedAs.isNotEmpty ? res.savedAs : item.name,
          source: 'File',
          at: DateTime.now(),
          size: res.size > 0 ? res.size : item.size,
          scanTriggered: res.scanTriggered,
          savedAs: res.savedAs,
          folder: res.folder,
        ));
      } catch (e) {
        if (mounted) {
          setState(() {
            item.status = QueueStatus.error;
            item.attempts++;
            item.message = e.toString();
          });
        }
      }
      _updateRunProgress();
    }
  }

  Widget _queueRow(BuildContext context, QueueItem item) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final Widget trailing;
    final Widget bottom;
    switch (item.status) {
      case QueueStatus.queued:
        trailing = const Icon(Icons.schedule);
        bottom = Text(
          item.cueText != null
              ? 'Single-file album — the server will split it into '
                  'tracks (${item.cueName ?? 'cue sheet'})'
              : item.playlistName != null
                  ? 'Part of the playlist "${item.playlistName}"'
                  : item.sizeNote
                      ? 'A file with this size is already in the '
                          'library — will upload anyway'
                      : 'Waiting',
          style: theme.textTheme.bodyMedium,
        );
      case QueueStatus.uploading:
        trailing = Text('${(item.progress * 100).round()}%',
            style: theme.textTheme.titleMedium);
        bottom = LinearProgressIndicator(value: item.progress);
      case QueueStatus.done:
        trailing = Icon(Icons.check_circle, color: Colors.green, size: 30);
        bottom = Text(
          [
            item.scanTriggered
                ? 'Saved as ${item.savedAs} · library scan started'
                : 'Saved as ${item.savedAs}',
            ...?item.result?.processingNotes,
            if (item.result?.via == 'zip' &&
                (item.result?.alsoSaved ?? 0) > 0)
              '+ ${item.result!.alsoSaved} more song'
                  '${item.result!.alsoSaved == 1 ? '' : 's'} from the ZIP',
          ].join(' · '),
          style: theme.textTheme.bodyMedium,
        );
      case QueueStatus.error:
        trailing = Icon(Icons.error, color: scheme.error, size: 30);
        bottom = Text(
          item.message ?? 'Upload failed',
          style:
              theme.textTheme.bodyMedium?.copyWith(color: scheme.error),
        );
      case QueueStatus.skipped:
        trailing =
            Icon(Icons.library_music, color: scheme.onSurfaceVariant, size: 30);
        bottom = Text(
          'Already in your library — skipped',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant),
        );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 14),
        child: Row(
          children: [
            Icon(Icons.music_note, size: 30, color: scheme.primary),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.name,
                      style: theme.textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  Text(formatBytes(item.size),
                      style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant)),
                  const SizedBox(height: 6),
                  bottom,
                ],
              ),
            ),
            const SizedBox(width: 12),
            trailing,
          ],
        ),
      ),
    );
  }

  Widget _statsCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    Widget stat(String value, String label) {
      return Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(value, style: theme.textTheme.headlineSmall),
            Text(
              label,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      );
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Your library', style: theme.textTheme.titleLarge),
            const SizedBox(height: 14),
            if (_statsError != null)
              Text(
                _statsError!,
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: scheme.error),
              )
            else if (_stats == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: LinearProgressIndicator(),
              )
            else
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  stat(thousands(_stats!.libraryFiles),
                      'Songs in the library'),
                  stat(thousands(_stats!.uploadedTotal),
                      'Uploaded via NaviUpload'),
                  if (_stats!.uploadedBytes > 0)
                    stat(formatBytes(_stats!.uploadedBytes), 'Added'),
                ],
              ),
            const SizedBox(height: 16),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: _scanBusy ? null : _refreshLibrary,
                icon: const Icon(Icons.refresh),
                label: const Text('Refresh library'),
              ),
            ),
            if (_scanBusy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            if (_scanOutcome != null) ...[
              const SizedBox(height: 12),
              Text(_scanOutcome!, style: theme.textTheme.bodyMedium),
            ],
          ],
        ),
      ),
    );
  }

  Widget _queueControls(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Wrap(
        spacing: 12,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          FilledButton.icon(
            onPressed: (_processing || _waitingCount == 0)
                ? null
                : () => unawaited(_runQueue()),
            icon: const Icon(Icons.cloud_upload),
            label: Text(_waitingCount == 1
                ? 'Upload 1 file'
                : 'Upload $_waitingCount files'),
          ),
          if (_processing)
            FilledButton.tonalIcon(
              onPressed: () => setState(() => _paused = !_paused),
              icon: Icon(_paused ? Icons.play_arrow : Icons.pause),
              label: Text(_paused ? 'Resume' : 'Pause'),
            ),
          if (!_processing && _failedCount > 0)
            FilledButton.tonalIcon(
              onPressed: _retryFailed,
              icon: const Icon(Icons.replay),
              label: Text(_failedCount == 1
                  ? 'Retry 1 failed'
                  : 'Retry $_failedCount failed'),
            ),
          TextButton(
            onPressed: () => setState(() {
              _queue.removeWhere(
                  (q) => q.status != QueueStatus.uploading);
            }),
            child: const Text('Clear list'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        const _SectionHeader('Upload files'),
        if (appState.updateVersion != null) ...[
          Card(
            color: scheme.primaryContainer,
            child: ListTile(
              leading: Icon(Icons.system_update,
                  color: scheme.onPrimaryContainer),
              title: Text(
                  'NaviUpload ${appState.updateVersion} is available'),
              subtitle: const Text(
                  'Get the new build from the GitHub release page. '
                  'Click to copy the link.'),
              trailing: IconButton(
                icon: const Icon(Icons.close),
                tooltip: 'Dismiss',
                onPressed: () => appState.dismissUpdate(),
              ),
              onTap: () async {
                await Clipboard.setData(
                    ClipboardData(text: appState.updateUrl ?? ''));
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                      content: Text('Release page link copied.')));
                }
              },
            ),
          ),
          const SizedBox(height: 8),
        ],
        _statsCard(context),
        const SizedBox(height: 8),
        ValueListenableBuilder<bool>(
          valueListenable: dragHover,
          builder: (context, dragging, _) => Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 24),
            decoration: BoxDecoration(
              color: dragging
                  ? scheme.primaryContainer
                  : scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(
                color: dragging ? scheme.primary : scheme.outlineVariant,
                width: dragging ? 3 : 2,
              ),
            ),
            child: Column(
              children: [
                Icon(Icons.cloud_upload,
                    size: 56,
                    color: dragging ? scheme.primary : scheme.onSurfaceVariant),
                const SizedBox(height: 12),
                Text(
                  dragging
                      ? 'Let go to add them'
                      : 'Drop audio files, folders or ZIPs here',
                  style: theme.textTheme.titleLarge,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 6),
                Text(
                  'A dropped folder adds every song inside it · a ZIP is unpacked on the server · album art and lyrics files beside the songs are embedded into them',
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: scheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 20),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: _pickFiles,
                      icon: const Icon(Icons.folder_open),
                      label: const Text('Choose audio files'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _pickFolder,
                      icon: const Icon(Icons.create_new_folder),
                      label: const Text('Choose a folder'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_queue.isNotEmpty) ...[
          const _SectionHeader('Queue'),
          _queueControls(context),
          for (final item in _queue) _queueRow(context, item),
        ] else ...[
          const SizedBox(height: 28),
          Center(
            child: Text(
              'Add files, then press Upload — they go one at a time, '
              'straight into the Navidrome library folder.',
              style: theme.textTheme.bodyLarge
                  ?.copyWith(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
          ),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// URL page: paste a link, the server downloads it into the library
// ---------------------------------------------------------------------------

class UrlPage extends StatefulWidget {
  const UrlPage({super.key});

  @override
  State<UrlPage> createState() => _UrlPageState();
}

class _UrlPageState extends State<UrlPage> {
  final TextEditingController _urlCtrl = TextEditingController();
  final List<UrlItem> _items = [];
  bool _busy = false;
  // Link batches queue behind the running one (1.5.0): links
  // arriving mid-batch (an .m3u hand-over, a second launch) used
  // to be dropped silently.
  Future<void> _linksChain = Future<void>.value();
  StreamSubscription<List<String>>? _inboundSub;

  @override
  void initState() {
    super.initState();
    // The download button label counts the links as they are typed.
    _urlCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    // Links handed over from elsewhere (1.4.0): the links inside an
    // .m3u playlist land here, where the server-fetch flow lives.
    _inboundSub = inboundUrls.stream.listen((links) {
      if (links.isNotEmpty) unawaited(_submitLinks(links));
    });
    for (final pending in takePendingInboundUrls()) {
      unawaited(_submitLinks(pending));
    }
  }

  @override
  void dispose() {
    _inboundSub?.cancel();
    _urlCtrl.dispose();
    super.dispose();
  }

  /// Split pasted text into links: whitespace-separated http(s)
  /// tokens, deduped, order preserved.
  static List<String> parseLinks(String text) {
    final seen = <String>{};
    final out = <String>[];
    for (final token in text.split(RegExp(r'\s+'))) {
      final t = token.trim();
      if ((t.startsWith('http://') || t.startsWith('https://')) &&
          seen.add(t)) {
        out.add(t);
      }
    }
    return out;
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim();
    if (text == null || text.isEmpty) return;
    setState(() {
      _urlCtrl.text = text;
    });
  }

  Future<void> _submit() async {
    if (_busy) return;
    final links = parseLinks(_urlCtrl.text);
    if (links.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Paste at least one link first.')),
      );
      return;
    }
    setState(() => _items.clear());
    await _submitLinks(links);
  }

  /// Run a batch of links through the server-fetch flow, appending
  /// them to the results list (the paste box starts a fresh list;
  /// handed-over links join the one already there).
  Future<void> _submitLinks(List<String> links) {
    if (links.isEmpty) return Future<void>.value();
    final run = _linksChain.then((_) => _submitLinksInner(links));
    _linksChain = run.catchError((_) {});
    return run;
  }

  Future<void> _submitLinksInner(List<String> links) async {
    if (!mounted) return;
    final batch = [for (final l in links) UrlItem(l)];
    setState(() {
      _busy = true;
      _items.addAll(batch);
    });
    try {
      for (final item in batch) {
        if (!mounted) return;
        setState(() => item.status = UrlStatus.busy);
        try {
          final res = await appState.api.uploadUrl(
            item.url,
            enrich: appState.enrichURLs,
            lyrics: appState.embedLyrics,
            sort: appState.sortFolders,
          );
          if (!mounted) return;
          setState(() {
            item.status = UrlStatus.done;
            item.result = res;
          });
          _recordHistory(item.url, res);
          if (res.scanTriggered) {
            unawaited(_verifyInLibrary(item, res));
          }
        } catch (e) {
          if (!mounted) return;
          setState(() {
            item.status = UrlStatus.error;
            item.message = e.toString();
          });
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// One history entry per saved file: every entry of files[] when
  /// the server returned a list (playlists, ZIPs), else the single
  /// result itself.
  void _recordHistory(String url, UploadResult res) {
    var first = true;
    void addOne(String savedAs, int size, bool scan) {
      appState.addHistory(HistoryItem(
        name: savedAs.isNotEmpty ? savedAs : url,
        source: 'URL',
        at: DateTime.now(),
        size: size,
        scanTriggered: scan,
        savedAs: savedAs,
        folder: res.folder,
        // The batch's failed tracks ride on its first entry, so
        // History can offer a retry for just those.
        failedTracks: first ? res.failedTracks : const [],
        sourceUrl: first ? url : '',
      ));
      first = false;
    }

    if (res.files.isNotEmpty) {
      for (final f in res.files) {
        addOne(f.savedAs, f.size, f.scanTriggered);
      }
    } else {
      addOne(res.savedAs, res.size, res.scanTriggered);
    }
  }

  /// A few seconds after a scan-triggered save, ask the server
  /// whether Navidrome has indexed the track yet.
  Future<void> _verifyInLibrary(UrlItem item, UploadResult res) async {
    await Future<void>.delayed(const Duration(seconds: 5));
    if (!mounted) return;
    final title = res.matchedTitle ?? _searchTitle(res.savedAs);
    try {
      final m = await appState.api.inLibrary(title, '');
      if (!mounted) return;
      if (m.found) {
        setState(() => item.libraryNote = 'In your Navidrome library ✓');
      } else if (m.configured) {
        setState(() =>
            item.libraryNote = 'Saved — Navidrome has not indexed it yet');
      }
    } catch (_) {
      // Confirmation is best-effort; the save itself already landed.
    }
  }

  /// "Artist - Title.mp3" → "Artist Title" as a search hint.
  static String _searchTitle(String savedAs) {
    var name = savedAs;
    final dot = name.lastIndexOf('.');
    if (dot > 0) name = name.substring(0, dot);
    return name.replaceAll(' - ', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  Widget _urlRow(BuildContext context, UrlItem item) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final Widget trailing;
    final List<String> lines = [];
    switch (item.status) {
      case UrlStatus.waiting:
        trailing = const Icon(Icons.schedule);
        lines.add('Waiting');
      case UrlStatus.busy:
        trailing = const SizedBox(
          width: 26,
          height: 26,
          child: CircularProgressIndicator(strokeWidth: 3),
        );
        lines.add('Downloading — the server is fetching this link…');
      case UrlStatus.done:
        trailing = Icon(Icons.check_circle, color: Colors.green, size: 30);
        final res = item.result!;
        lines.add(res.scanTriggered
            ? 'Saved as ${res.savedAs} · library scan started'
            : 'Saved as ${res.savedAs}');
        if (res.alsoSaved > 0) {
          lines.add(res.alsoSaved == 1
              ? '+ 1 more file from this link'
              : '+ ${res.alsoSaved} more files from this link');
        }
        if (res.processingNotes.isNotEmpty) {
          lines.add(res.processingNotes.join(' · '));
        }
        if (item.libraryNote != null) lines.add(item.libraryNote!);
      case UrlStatus.error:
        trailing = Icon(Icons.error, color: scheme.error, size: 30);
        lines.add(item.message ?? 'Download failed');
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 12, 18, 14),
        child: Row(
          children: [
            Icon(Icons.link, size: 30, color: scheme.primary),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.url,
                      style: theme.textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 6),
                  Text(
                    lines.join('\n'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: item.status == UrlStatus.error
                          ? scheme.error
                          : null,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            trailing,
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final linkCount = parseLinks(_urlCtrl.text).length;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        const _SectionHeader('Add from a URL'),
        Text(
          'Paste a link and the server downloads it into your library. '
          'A direct audio link is saved as-is. Google Drive file links '
          'download directly. Spotify track, album and playlist links '
          'are resolved song by song and downloaded with their exact '
          'titles and artists. Links on supported '
          'file hosters are fetched through your TorBox or Premiumize '
          'account when the server has a key for one. Any other page '
          'link — YouTube, SoundCloud and similar — is fetched on the '
          'server with yt-dlp and converted to audio there.',
          style: theme.textTheme.bodyLarge
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: TextField(
                controller: _urlCtrl,
                style: theme.textTheme.bodyLarge,
                decoration: const InputDecoration(
                  labelText: 'URLs',
                  hintText: 'https://…',
                  border: OutlineInputBorder(),
                ),
                keyboardType: TextInputType.multiline,
                minLines: 3,
                maxLines: 8,
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: _busy ? null : _paste,
              icon: const Icon(Icons.content_paste),
              label: const Text('Paste'),
              style: OutlinedButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                textStyle:
                    const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(28)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Text(
          'One link per line. Spotify track, album and playlist links '
          'and YouTube playlists add every song in them (up to 50).',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 18),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed: _busy ? null : _submit,
            icon: const Icon(Icons.download),
            label: Text(linkCount > 1
                ? 'Download $linkCount links'
                : 'Download to Navidrome'),
          ),
        ),
        if (_busy) ...[
          const SizedBox(height: 20),
          const LinearProgressIndicator(),
        ],
        if (_items.isNotEmpty) ...[
          const SizedBox(height: 10),
          for (final item in _items) _urlRow(context, item),
        ],
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// History page: everything this app has uploaded, newest first
// ---------------------------------------------------------------------------

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key});

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  // The server's own upload log, fetched once when the page is
  // created and merged into the display in memory (local history
  // storage stays exactly as it was).
  List<HistoryItem> _serverEntries = [];
  bool _retryBusy = false;

  /// Ask the server to fetch just this entry's failed tracks again,
  /// record what landed, and shrink the entry's failed list to
  /// whatever is still missing.
  Future<void> _retryFailed(HistoryItem h) async {
    if (_retryBusy) return;
    setState(() => _retryBusy = true);
    try {
      final res = await appState.api.retryTracks(
        h.failedTracks,
        enrich: appState.enrichURLs,
        lyrics: appState.embedLyrics,
        sort: appState.sortFolders,
      );
      final saved = res.files.isNotEmpty ? res.files : [res];
      for (final f in saved) {
        appState.addHistory(HistoryItem(
          name: f.savedAs.isNotEmpty ? f.savedAs : 'Retried track',
          source: 'URL',
          at: DateTime.now(),
          size: f.size,
          scanTriggered: f.scanTriggered,
          savedAs: f.savedAs,
          folder: f.folder,
          failedTracks: f == saved.first ? res.failedTracks : const [],
          sourceUrl: h.sourceUrl,
        ));
      }
      // The fresh first entry above carries whatever is still
      // failing; this entry's retry offer is spent.
      appState.replaceHistoryFailedTracks(h, const []);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(res.failedTracks.isEmpty
              ? 'All failed tracks downloaded.'
              : '${res.failedTracks.length} track(s) still failing.'),
        ));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.toString())));
      }
    } finally {
      if (mounted) setState(() => _retryBusy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadServer());
  }

  Future<void> _loadServer() async {
    while (!appState.booted) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!mounted) return;
    }
    try {
      final entries = await appState.api.fetchRecent();
      if (!mounted) return;
      setState(() => _serverEntries = entries);
    } catch (_) {
      // Server history is a bonus; local history still shows.
    }
  }

  /// Local entries plus server entries that are not already here:
  /// a server entry matching a local one on name + size within
  /// 10 minutes is the same upload seen from both sides.
  List<HistoryItem> get _merged {
    final local = appState.history;
    final merged = [...local];
    for (final s in _serverEntries) {
      final duplicate = local.any((l) =>
          l.name == s.name &&
          l.size == s.size &&
          l.at.difference(s.at).inMinutes.abs() <= 10);
      if (!duplicate) merged.add(s);
    }
    merged.sort((a, b) => b.at.compareTo(a.at));
    return merged;
  }

  Future<void> _confirmClear(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear history?'),
        content: const Text(
            'This only clears the list on this computer — the songs '
            'stay in your Navidrome library.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (ok == true) {
      appState.clearHistory();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final items = _merged;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        Row(
          children: [
            const Expanded(child: _SectionHeader('History')),
            TextButton.icon(
              onPressed:
                  items.isEmpty ? null : () => _confirmClear(context),
              icon: const Icon(Icons.delete_outline),
              label: const Text('Clear all'),
            ),
          ],
        ),
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 60),
            child: Column(
              children: [
                Icon(Icons.history, size: 64, color: scheme.onSurfaceVariant),
                const SizedBox(height: 14),
                Text('Nothing uploaded yet',
                    style: theme.textTheme.titleLarge),
                const SizedBox(height: 6),
                Text(
                  'Uploads from this computer will be listed here.',
                  style: theme.textTheme.bodyLarge
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          )
        else
          for (final h in items)
            Card(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ListTile(
                leading: Icon(
                  h.source == 'URL' ? Icons.link : Icons.music_note,
                  size: 30,
                  color: scheme.primary,
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(h.name,
                          style: theme.textTheme.titleMedium),
                    ),
                    if (h.fromServer) ...[
                      const SizedBox(width: 10),
                      Chip(
                        label: const Text('Server'),
                        labelStyle: theme.textTheme.bodySmall,
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ],
                ),
                subtitle: Text(
                  [
                    h.source,
                    formatDateTime(h.at),
                    if (h.size > 0) formatBytes(h.size),
                    h.scanTriggered ? 'Scan started' : 'Scan pending',
                    if (h.folder.isNotEmpty) 'Filed under ${h.folder}',
                  ].join(' · '),
                  style: theme.textTheme.bodyMedium,
                ),
                  ),
                  if (h.failedTracks.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 12, 10),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${h.failedTracks.length} track'
                              '${h.failedTracks.length == 1 ? '' : 's'} '
                              "didn't download: "
                              '${h.failedTracks.take(3).join(', ')}'
                              '${h.failedTracks.length > 3 ? '…' : ''}',
                              style: theme.textTheme.bodyMedium
                                  ?.copyWith(color: scheme.error),
                            ),
                          ),
                          TextButton.icon(
                            onPressed:
                                _retryBusy ? null : () => _retryFailed(h),
                            icon: const Icon(Icons.refresh, size: 18),
                            label: Text(_retryBusy ? 'Retrying…' : 'Retry'),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Settings page: server, token, connection test, accent, appearance
// ---------------------------------------------------------------------------

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final TextEditingController _urlCtrl = TextEditingController();
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _torboxCtrl = TextEditingController();
  final TextEditingController _premiumizeCtrl = TextEditingController();
  bool _synced = false;
  String? _backupNote;

  /// Write the keys backup JSON (same shape as the iOS app's) to a
  /// file the user picks.
  Future<void> _exportKeys() async {
    final backup = <String, dynamic>{
      'app': 'NaviUpload',
      'version': 1,
      'server': appState.serverUrl,
      'token': appState.token ?? '',
      'torbox_key': appState.torboxKey ?? '',
      'premiumize_key': appState.premiumizeKey ?? '',
    };
    final bytes =
        utf8.encode(const JsonEncoder.withIndent('  ').convert(backup));
    try {
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save NaviUpload keys backup',
        fileName: 'NaviUpload-Keys.json',
        type: FileType.custom,
        allowedExtensions: const ['json'],
        bytes: bytes,
      );
      if (path == null) return; // user cancelled
      // Some platform versions return a path without writing when
      // bytes are passed — write it ourselves to be sure.
      await File(path).writeAsBytes(bytes, flush: true);
      setState(() => _backupNote = 'Keys exported to $path');
    } catch (e) {
      setState(() => _backupNote = 'Export failed: $e');
    }
  }

  /// Read a keys backup JSON back in and apply what it carries.
  Future<void> _importKeys() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json'],
        withData: true,
      );
      final file = (picked == null || picked.files.isEmpty)
          ? null
          : picked.files.single;
      if (file == null) return; // user cancelled
      var bytes = file.bytes;
      if (bytes == null && file.path != null) {
        bytes = await File(file.path!).readAsBytes();
      }
      if (bytes == null) {
        setState(() => _backupNote = 'Could not read that file.');
        return;
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map || decoded['app'] != 'NaviUpload') {
        setState(() =>
            _backupNote = 'That file is not a NaviUpload keys backup.');
        return;
      }
      String field(String key) => (decoded[key] as String? ?? '').trim();
      if (field('server').isNotEmpty) {
        await appState.setServerUrl(field('server'));
      }
      if (field('token').isNotEmpty) {
        await appState.setToken(field('token'));
      }
      if (field('torbox_key').isNotEmpty) {
        await appState.setTorboxKey(field('torbox_key'));
      }
      if (field('premiumize_key').isNotEmpty) {
        await appState.setPremiumizeKey(field('premiumize_key'));
      }
      // Force the fields to re-read state (1.5.0): _syncFromState
      // normally runs once, so imported values never showed and
      // Save wrote the stale field contents back over them.
      _synced = false;
      await _syncFromState();
      setState(() => _backupNote =
          'Keys imported — use Test connection to confirm.');
    } catch (_) {
      setState(() => _backupNote =
          'Could not read that file — it is not a valid NaviUpload '
          'JSON backup.');
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_syncFromState());
  }

  /// The text fields are created before AppState.boot() finishes
  /// loading the saved values, so pull them in once boot lands.
  Future<void> _syncFromState() async {
    while (!appState.booted) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (!mounted || _synced) return;
    _synced = true;
    setState(() {
      _urlCtrl.text = appState.serverUrl;
      _tokenCtrl.text = appState.token ?? '';
      _torboxCtrl.text = appState.torboxKey ?? '';
      _premiumizeCtrl.text = appState.premiumizeKey ?? '';
    });
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    _tokenCtrl.dispose();
    _torboxCtrl.dispose();
    _premiumizeCtrl.dispose();
    super.dispose();
  }

  void _snack(String text) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text)));
  }

  Widget _switchRow(BuildContext context, String label, bool value,
      ValueChanged<bool> onChanged) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Expanded(child: Text(label, style: theme.textTheme.bodyLarge)),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }

  /// "Saved (N characters)" note under a debrid key field, or nothing
  /// when no key is stored.
  Widget _savedLine(BuildContext context, String? key) {
    if (key == null || key.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        'Saved (${key.length} characters)',
        style: theme.textTheme.bodyMedium
            ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
      ),
    );
  }

  Widget _connectionResult(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    if (appState.checkingHealth) {
      return const Padding(
        padding: EdgeInsets.only(top: 16),
        child: LinearProgressIndicator(),
      );
    }
    if (appState.lastHealth != null) {
      final h = appState.lastHealth!;
      return Card(
        child: ListTile(
          leading:
              const Icon(Icons.check_circle, color: Colors.green, size: 34),
          title: Text('Connected', style: theme.textTheme.titleMedium),
          subtitle: Text(
            [
              'Library has ${thousands(h.libraryFiles)} songs',
              h.scanConfigured
                  ? 'Instant scan is set up on the server'
                  : 'Instant scan not configured — Navidrome picks '
                      'uploads up on its own scan',
              if (appState.tokenCheck == 'accepted')
                'Token accepted'
              else if (appState.tokenCheck == 'rejected')
                'Token REJECTED — re-paste the server UPLOAD_TOKEN above'
              else if (appState.tokenCheck == 'missing')
                'No token saved yet',
            ].join(' · '),
            style: theme.textTheme.bodyMedium,
          ),
        ),
      );
    }
    if (appState.healthError != null) {
      return Card(
        child: ListTile(
          leading: Icon(Icons.error, color: scheme.error, size: 34),
          title: Text('Could not connect', style: theme.textTheme.titleMedium),
          subtitle: Text(
            appState.healthError!,
            style:
                theme.textTheme.bodyMedium?.copyWith(color: scheme.error),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
      children: [
        const _SectionHeader('Server'),
        TextField(
          controller: _urlCtrl,
          style: theme.textTheme.bodyLarge,
          decoration: const InputDecoration(
            labelText: 'Server address',
            hintText: 'https://upload.07051969.xyz',
            border: OutlineInputBorder(),
          ),
          keyboardType: TextInputType.url,
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonal(
            onPressed: () async {
              await appState.setServerUrl(_urlCtrl.text);
              _urlCtrl.text = appState.serverUrl;
              if (mounted) _snack('Server address saved.');
            },
            child: const Text('Save address'),
          ),
        ),
        const _SectionHeader('Upload token'),
        TextField(
          controller: _tokenCtrl,
          style: theme.textTheme.bodyLarge,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'Token',
            hintText: 'The token printed when the server was installed',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonal(
            onPressed: () async {
              await appState.setToken(_tokenCtrl.text);
              if (mounted) _snack('Token saved on this computer.');
            },
            child: const Text('Save token'),
          ),
        ),
        const _SectionHeader('Debrid services (optional)'),
        Text(
          'Keys are stored in Windows secure storage and sent to your '
          'NaviUpload server with URL downloads. Leave a key blank to '
          'use the key configured on the server itself.',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _torboxCtrl,
          style: theme.textTheme.bodyLarge,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'TorBox API key',
            hintText: 'From torbox.app — Settings, API',
            border: OutlineInputBorder(),
          ),
        ),
        _savedLine(context, appState.torboxKey),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonal(
            onPressed: () async {
              await appState.setTorboxKey(_torboxCtrl.text);
              if (mounted) _snack('TorBox key saved on this computer.');
            },
            child: const Text('Save TorBox key'),
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _premiumizeCtrl,
          style: theme.textTheme.bodyLarge,
          obscureText: true,
          decoration: const InputDecoration(
            labelText: 'Premiumize API key',
            hintText: 'From premiumize.me — Account, API key',
            border: OutlineInputBorder(),
          ),
        ),
        _savedLine(context, appState.premiumizeKey),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonal(
            onPressed: () async {
              await appState.setPremiumizeKey(_premiumizeCtrl.text);
              if (mounted) {
                _snack('Premiumize key saved on this computer.');
              }
            },
            child: const Text('Save Premiumize key'),
          ),
        ),
        const _SectionHeader('Processing'),
        _switchRow(context, 'Clean up metadata — URL downloads',
            appState.enrichURLs, (v) => appState.setEnrichURLs(v)),
        _switchRow(context, 'Clean up metadata — file uploads',
            appState.enrichFiles, (v) => appState.setEnrichFiles(v)),
        _switchRow(context, 'Fetch & embed lyrics', appState.embedLyrics,
            (v) => appState.setEmbedLyrics(v)),
        _switchRow(context, 'File into Artist / Album folders',
            appState.sortFolders, (v) => appState.setSortFolders(v)),
        _switchRow(context, 'Skip songs already in the library',
            appState.skipDuplicates, (v) => appState.setSkipDuplicates(v)),
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            'The server identifies each song (iTunes, then MusicBrainz '
            '+ Cover Art Archive) and embeds proper title, artist, '
            'album and cover art into the audio file. Lyrics come from '
            'LRCLIB and are embedded into the file too. File uploads '
            'are left untagged by default — albums usually arrive '
            'already tagged.',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const _SectionHeader('Connection'),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.icon(
            onPressed: appState.checkingHealth
                ? null
                : () => unawaited(appState.testConnection()),
            icon: const Icon(Icons.network_check),
            label: const Text('Test connection'),
          ),
        ),
        _connectionResult(context),
        const _SectionHeader('Accent color'),
        SizedBox(
          height: 62,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: kAccents.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (context, i) {
              final a = kAccents[i];
              final selected = i == appState.accentIndex;
              return GestureDetector(
                onTap: () => appState.setAccent(i),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: a.seed,
                        shape: BoxShape.circle,
                        border: selected
                            ? Border.all(color: scheme.onSurface, width: 3)
                            : null,
                      ),
                      child: selected
                          ? const Icon(Icons.check,
                              color: Colors.white, size: 22)
                          : null,
                    ),
                    const SizedBox(height: 3),
                    Text(a.name, style: theme.textTheme.bodySmall),
                  ],
                ),
              );
            },
          ),
        ),
        const _SectionHeader('Library'),
        Card(
          child: ListTile(
            leading: const Icon(Icons.copy_all_outlined),
            title: const Text('Find duplicate songs'),
            subtitle: const Text(
                'Songs that exist more than once, and the space the '
                'extra copies waste. Delete extras from inside the app.'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                  builder: (_) => const DuplicatesPage()),
            ),
          ),
        ),
        const _SectionHeader('Backup'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.upload_file_outlined),
                title: const Text('Export keys as JSON'),
                subtitle: const Text(
                    'One file with your server, upload token and both '
                    'debrid keys — the same file works in the iOS app.'),
                onTap: _exportKeys,
              ),
              ListTile(
                leading: const Icon(Icons.download_outlined),
                title: const Text('Import keys from JSON'),
                subtitle: const Text(
                    'Fill in whatever a backup file carries; the rest '
                    'stays as-is.'),
                onTap: _importKeys,
              ),
              if (_backupNote != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(_backupNote!,
                        style: theme.textTheme.bodyMedium),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            'The backup file contains your keys — treat it like a '
            'password.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const _SectionHeader('Appearance'),
        SegmentedButton<int>(
          segments: const [
            ButtonSegment(
              value: 0,
              icon: Icon(Icons.brightness_auto),
              label: Text('System'),
            ),
            ButtonSegment(
              value: 1,
              icon: Icon(Icons.light_mode),
              label: Text('Light'),
            ),
            ButtonSegment(
              value: 2,
              icon: Icon(Icons.dark_mode),
              label: Text('Dark'),
            ),
          ],
          selected: {appState.appearanceMode},
          onSelectionChanged: (s) => appState.setAppearance(s.first),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'System follows your Windows Light / Dark setting; Light '
            'and Dark lock the app to that look.',
            style: theme.textTheme.bodySmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const _SectionHeader('Windows'),
        _switchRow(context, 'Run in the system tray', appState.trayEnabled,
            (v) => appState.setTrayEnabled(v)),
        _switchRow(context, 'Start with Windows', appState.startWithWindows,
            (v) => appState.setStartWithWindows(v)),
        _switchRow(context, 'Explorer right-click: Send to Navidrome',
            appState.explorerMenu, (v) => appState.setExplorerMenu(v)),
        _switchRow(context, 'Notify when uploads finish',
            appState.notificationsEnabled,
            (v) => appState.setNotificationsEnabled(v)),
        _switchRow(context, 'Review tags before uploading',
            appState.reviewTags, (v) => appState.setReviewTags(v)),
        _switchRow(context, 'Watch a folder for new music',
            appState.watchFolderEnabled,
            (v) => appState.setWatchFolderEnabled(v)),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  appState.watchFolderPath.isEmpty
                      ? 'No watch folder chosen yet'
                      : appState.watchFolderPath,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              const SizedBox(width: 12),
              OutlinedButton(
                onPressed: () async {
                  final dir = await FilePicker.platform.getDirectoryPath();
                  if (dir != null) await appState.setWatchFolderPath(dir);
                },
                child: const Text('Choose folder'),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
            'With the tray on, closing the window keeps uploads running '
            'in the background: reopen NaviUpload from the tray icon. '
            'The watch folder uploads every song that lands in it (it '
            'waits until a file has finished copying first), including '
            'whole albums in subfolders. Files already in the folder '
            'when you first choose it are not uploaded; drop the folder '
            'on the window if you want those too. "Review tags" opens a '
            'tag editor for each batch before anything is sent.',
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ),
        const _SectionHeader('About'),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const AppIconBadge(size: 40),
                title: Text('NaviUpload $kAppVersion',
                    style: theme.textTheme.titleMedium),
                subtitle: Text(
                  'Upload music to your Navidrome library from files or '
                  'URLs.',
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              ListTile(
                leading: const Icon(Icons.code),
                title: const Text('GitHub repository'),
                subtitle: const Text('github.com/c12n/navidrome-uploader'),
                trailing: const Icon(Icons.open_in_new, size: 20),
                onTap: () async {
                  try {
                    await Process.run(
                        'cmd',
                        [
                          '/c',
                          'start',
                          '',
                          'https://github.com/c12n/navidrome-uploader'
                        ],
                        runInShell: true);
                  } catch (_) {
                    if (mounted) _snack('Could not open the browser.');
                  }
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Duplicate finder page: songs that exist more than once in the
// library (server GET /duplicates), with per-copy delete (POST
// /delete). The biggest copy of each song is marked as the keeper;
// deleting is always confirmed first.
// ---------------------------------------------------------------------------

class DuplicatesPage extends StatefulWidget {
  const DuplicatesPage({super.key});

  @override
  State<DuplicatesPage> createState() => _DuplicatesPageState();
}

class _DuplicatesPageState extends State<DuplicatesPage> {
  DuplicatesResult? _result;
  bool _loading = true;
  bool _deleting = false;
  String? _error;
  String? _note;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final r = await appState.api.fetchDuplicates();
      if (mounted) {
        setState(() {
          _result = r;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _confirmDelete(List<DuplicateFileInfo> files) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(files.length == 1
            ? 'Delete this copy?'
            : 'Delete ${files.length} copies?'),
        content: const Text(
            'This removes the file from your server for good. The '
            'biggest copy of each song is kept.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _deleting = true);
    try {
      final res =
          await appState.api.deleteFiles([for (final f in files) f.file]);
      _note = res.errorCount == 0
          ? 'Deleted ${res.deleted.length} file(s).'
          : 'Deleted ${res.deleted.length}; ${res.errorCount} could '
              'not be deleted.';
      await _load();
    } catch (e) {
      _note = e.toString();
    }
    if (mounted) setState(() => _deleting = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Duplicate songs')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('Could not scan the library',
                          style: theme.textTheme.titleLarge),
                      const SizedBox(height: 8),
                      Text(_error!,
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(color: scheme.error)),
                      const SizedBox(height: 16),
                      FilledButton.tonal(
                          onPressed: _load, child: const Text('Retry')),
                    ],
                  ),
                )
              : _result == null || _result!.groups.isEmpty
                  ? Center(
                      child: Text(
                        'No duplicates — every song in your library '
                        'exists exactly once.',
                        style: theme.textTheme.titleMedium,
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
                      children: [
                        Text(
                          '${_result!.groupCount} songs are duplicated '
                          '(${_result!.fileCount} files) · '
                          '${formatBytes(_result!.wastedBytes)} wasted',
                          style: theme.textTheme.bodyLarge?.copyWith(
                              color: scheme.onSurfaceVariant),
                        ),
                        if (_note != null) ...[
                          const SizedBox(height: 8),
                          Text(_note!, style: theme.textTheme.bodyMedium),
                        ],
                        const SizedBox(height: 12),
                        for (final g in _result!.groups)
                          Card(
                            margin: const EdgeInsets.only(bottom: 12),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(
                                  16, 12, 16, 8),
                              child: Column(
                                crossAxisAlignment:
                                    CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    g.artist.isEmpty
                                        ? g.title
                                        : '${g.artist} — ${g.title}',
                                    style: theme.textTheme.titleMedium,
                                  ),
                                  const SizedBox(height: 6),
                                  for (var i = 0; i < g.files.length; i++)
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            '${g.files[i].file}  ·  '
                                            '${formatBytes(g.files[i].size)}',
                                            style:
                                                theme.textTheme.bodyMedium,
                                          ),
                                        ),
                                        if (i == 0)
                                          Text(
                                            'Keep',
                                            style: theme
                                                .textTheme.bodyMedium
                                                ?.copyWith(
                                                    color: Colors.green,
                                                    fontWeight:
                                                        FontWeight.bold),
                                          )
                                        else
                                          TextButton(
                                            onPressed: _deleting
                                                ? null
                                                : () => _confirmDelete(
                                                    [g.files[i]]),
                                            child: const Text('Delete'),
                                          ),
                                      ],
                                    ),
                                  if (g.files.length > 2)
                                    Align(
                                      alignment: Alignment.centerRight,
                                      child: TextButton.icon(
                                        onPressed: _deleting
                                            ? null
                                            : () => _confirmDelete(
                                                g.files.sublist(1)),
                                        icon: const Icon(
                                            Icons.delete_sweep_outlined,
                                            size: 18),
                                        label: const Text(
                                            'Delete extra copies'),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
    );
  }
}

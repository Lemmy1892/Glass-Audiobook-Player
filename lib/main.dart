import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const LiquidAudiobookApp());
}

class LiquidAudiobookApp extends StatelessWidget {
  const LiquidAudiobookApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Liquid AudioBooks',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        colorScheme: const ColorScheme.dark(
          primary: Colors.white,
          surface: Color(0xFF0E0E12),
        ),
        sliderTheme: SliderThemeData(
          trackHeight: 4,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
          activeTrackColor: Colors.white,
          inactiveTrackColor: Colors.white.withValues(alpha: 0.24),
          thumbColor: Colors.white,
        ),
      ),
      home: const AudiobookPlayerPage(),
    );
  }
}

class AudiobookTrack {
  final String path;
  final String title;
  final String bookTitle;
  final String author;
  final Duration? duration;

  const AudiobookTrack({
    required this.path,
    required this.title,
    required this.bookTitle,
    required this.author,
    this.duration,
  });
}

class AudiobookPlayerPage extends StatefulWidget {
  const AudiobookPlayerPage({super.key});

  @override
  State<AudiobookPlayerPage> createState() => _AudiobookPlayerPageState();
}

class _AudiobookPlayerPageState extends State<AudiobookPlayerPage>
    with WidgetsBindingObserver {
  static const _supportedExtensions = {'.mp3', '.m4a', '.m4b'};
  static const _coverFileNames = {
    'cover.jpg',
    'cover.jpeg',
    'cover.png',
    'folder.jpg',
    'folder.jpeg',
    'folder.png',
    'artwork.jpg',
    'artwork.png',
  };

  static const _prefFolderKey = 'audiobook_last_folder';
  static const _prefTrackPathKey = 'audiobook_last_track_path';
  static const _prefPositionMsKey = 'audiobook_last_position_ms';
  static const _prefSpeedKey = 'audiobook_playback_speed';

  static const _speedOptions = <double>[0.75, 1.0, 1.15, 1.25, 1.5, 1.75, 2.0];

  final AudioPlayer _player = AudioPlayer();
  final SharedPreferencesAsync _prefs = SharedPreferencesAsync();

  List<AudiobookTrack> _tracks = [];
  int _currentIndex = 0;
  String? _currentFolder;
  Uint8List? _coverArtBytes;

  bool _isScanning = false;
  bool _isPlaying = false;
  double _playbackSpeed = 1.0;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double? _dragSeekMs;

  Timer? _autoSaveTimer;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  StreamSubscription<PlayerState>? _stateSub;
  StreamSubscription<int?>? _indexSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bindPlayerStreams();
    _restoreLastSession();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _savePlaybackState();
    _autoSaveTimer?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _stateSub?.cancel();
    _indexSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _savePlaybackState();
    }
  }

  void _bindPlayerStreams() {
    _posSub = _player.positionStream.listen((pos) {
      if (!mounted) return;
      setState(() => _position = pos);
    });

    _durSub = _player.durationStream.listen((dur) {
      if (!mounted) return;
      setState(() => _duration = dur ?? Duration.zero);
    });

    _stateSub = _player.playerStateStream.listen((state) {
      if (!mounted) return;
      final playing =
          state.playing && state.processingState != ProcessingState.completed;
      setState(() => _isPlaying = playing);

      if (state.processingState == ProcessingState.completed) {
        _savePlaybackState();
      }
    });

    _indexSub = _player.currentIndexStream.listen((index) {
      if (!mounted || index == null || index < 0 || index >= _tracks.length) {
        return;
      }
      if (index != _currentIndex) {
        setState(() => _currentIndex = index);
        _loadArtworkForTrack(_tracks[index]);
        _savePlaybackState();
      }
    });

    _autoSaveTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) {
        if (_isPlaying) {
          _savePlaybackState();
        }
      },
    );
  }

  Future<void> _restoreLastSession() async {
    final savedFolder = await _prefs.getString(_prefFolderKey);
    final savedTrackPath = await _prefs.getString(_prefTrackPathKey);
    final savedPositionMs = await _prefs.getInt(_prefPositionMsKey) ?? 0;
    final savedSpeed = await _prefs.getDouble(_prefSpeedKey) ?? 1.0;

    if (mounted) {
      setState(() => _playbackSpeed = savedSpeed);
    }
    await _player.setSpeed(savedSpeed);

    if (savedFolder != null && Directory(savedFolder).existsSync()) {
      await _scanAndLoadFolder(
        savedFolder,
        resumeTrackPath: savedTrackPath,
        resumePosition: Duration(milliseconds: savedPositionMs),
        autoPlay: false,
      );
    }
  }

  Future<void> _savePlaybackState() async {
    if (_currentFolder == null || _tracks.isEmpty) return;
    final safeIndex = _currentIndex.clamp(0, _tracks.length - 1);
    await _prefs.setString(_prefFolderKey, _currentFolder!);
    await _prefs.setString(_prefTrackPathKey, _tracks[safeIndex].path);
    await _prefs.setInt(_prefPositionMsKey, _player.position.inMilliseconds);
    await _prefs.setDouble(_prefSpeedKey, _playbackSpeed);
  }

  Future<bool> _ensureStoragePermission() async {
    if (!Platform.isAndroid) return true;

    final audioStatus = await Permission.audio.request();
    if (audioStatus.isGranted) return true;

    final storageStatus = await Permission.storage.request();
    if (storageStatus.isGranted) return true;

    if (mounted) {
      _showMessage(
        'Audio permission is required to scan your audiobook folders.',
      );
    }
    return false;
  }

  Future<void> _pickFolder() async {
    final granted = await _ensureStoragePermission();
    if (!granted) return;

    final folderPath = await FilePicker.getDirectoryPath(
      dialogTitle: 'Select Audiobook Folder',
    );
    if (folderPath == null) return;

    await _scanAndLoadFolder(folderPath, autoPlay: false);
  }

  Future<void> _scanAndLoadFolder(
    String folderPath, {
    String? resumeTrackPath,
    Duration resumePosition = Duration.zero,
    bool autoPlay = false,
  }) async {
    setState(() {
      _isScanning = true;
      _currentFolder = folderPath;
    });

    try {
      final dir = Directory(folderPath);
      if (!await dir.exists()) {
        _showMessage('Folder not found: $folderPath');
        return;
      }

      final audioFiles = await _collectAudioFiles(dir);
      audioFiles.sort((a, b) => _naturalCompare(a.path, b.path));

      if (audioFiles.isEmpty) {
        await _player.stop();
        setState(() {
          _tracks = [];
          _coverArtBytes = null;
          _position = Duration.zero;
          _duration = Duration.zero;
        });
        _showMessage('No MP3, M4A, or M4B files found in this folder.');
        return;
      }

      final folderName = p.basename(folderPath);
      final parsedTracks = <AudiobookTrack>[];

      for (final file in audioFiles) {
        parsedTracks.add(_readTrackInfo(file, fallbackBookTitle: folderName));
        // Yield briefly to keep UI animations smooth on large audiobooks.
        if (parsedTracks.length % 12 == 0) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      int initialIndex = 0;
      if (resumeTrackPath != null) {
        final found = parsedTracks.indexWhere((t) => t.path == resumeTrackPath);
        if (found != -1) initialIndex = found;
      }

      final sources = parsedTracks
          .map((track) => AudioSource.file(track.path))
          .toList(growable: false);

      await _player.setAudioSources(
        sources,
        initialIndex: initialIndex,
        initialPosition: resumePosition,
      );
      await _player.setSpeed(_playbackSpeed);

      if (!mounted) return;
      setState(() {
        _tracks = parsedTracks;
        _currentIndex = initialIndex;
        _position = resumePosition;
      });

      await _loadArtworkForTrack(parsedTracks[initialIndex]);
      await _savePlaybackState();

      if (autoPlay) {
        await _player.play();
      }
    } catch (e) {
      _showMessage('Failed to load folder: $e');
    } finally {
      if (mounted) {
        setState(() => _isScanning = false);
      }
    }
  }

  Future<List<File>> _collectAudioFiles(Directory root) async {
    final files = <File>[];
    final queue = <Directory>[root];

    while (queue.isNotEmpty) {
      final current = queue.removeLast();
      try {
        await for (final entity in current.list(followLinks: false)) {
          if (entity is Directory) {
            final name = p.basename(entity.path);
            if (!name.startsWith('.')) {
              queue.add(entity);
            }
          } else if (entity is File) {
            final ext = p.extension(entity.path).toLowerCase();
            if (_supportedExtensions.contains(ext)) {
              files.add(entity);
            }
          }
        }
      } catch (_) {
        // Ignore restricted system subdirectories on Android storage.
      }
    }
    return files;
  }

  AudiobookTrack _readTrackInfo(File file, {required String fallbackBookTitle}) {
    String? title;
    String? album;
    String? artist;
    Duration? duration;

    try {
      final metadata = readMetadata(file, getImage: false);
      title = _cleanString(metadata.title);
      album = _cleanString(metadata.album);
      artist = _cleanString(metadata.artist);
      duration = metadata.duration;
    } catch (_) {
      // Fallback to filename when tags are missing or container isn't recognized.
    }

    return AudiobookTrack(
      path: file.path,
      title: (title != null && title.isNotEmpty)
          ? title
          : p.basenameWithoutExtension(file.path),
      bookTitle: (album != null && album.isNotEmpty) ? album : fallbackBookTitle,
      author: (artist != null && artist.isNotEmpty) ? artist : 'Offline Audiobook',
      duration: duration,
    );
  }

  Future<void> _loadArtworkForTrack(AudiobookTrack track) async {
    Uint8List? bytes;

    // 1. Try embedded artwork from the current audio file.
    try {
      final meta = readMetadata(File(track.path), getImage: true);
      if (meta.pictures.isNotEmpty) {
        final frontCover = meta.pictures.firstWhere(
          (pic) => pic.pictureType == PictureType.coverFront,
          orElse: () => meta.pictures.first,
        );
        bytes = frontCover.bytes;
      }
    } catch (_) {}

    // 2. Fallback to cover.jpg / folder.jpg / cover.png inside the track or root folder.
    if (bytes == null) {
      final dirsToCheck = <String>{
        p.dirname(track.path),
        if (_currentFolder != null) _currentFolder!,
      };
      for (final dirPath in dirsToCheck) {
        final found = await _findFolderCover(dirPath);
        if (found != null) {
          bytes = found;
          break;
        }
      }
    }

    if (mounted) {
      setState(() => _coverArtBytes = bytes);
    }
  }

  Future<Uint8List?> _findFolderCover(String dirPath) async {
    try {
      final dir = Directory(dirPath);
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File) {
          final lowerName = p.basename(entity.path).toLowerCase();
          if (_coverFileNames.contains(lowerName)) {
            return await entity.readAsBytes();
          }
        }
      }
    } catch (_) {}
    return null;
  }

  String? _cleanString(String? value) {
    if (value == null) return null;
    final cleaned = value.replaceAll('\u0000', '').trim();
    return cleaned.isEmpty ? null : cleaned;
  }

  int _naturalCompare(String a, String b) {
    final nameA = p.basename(a).toLowerCase();
    final nameB = p.basename(b).toLowerCase();
    final tokenRegex = RegExp(r'(\d+|\D+)');
    final tokensA = tokenRegex.allMatches(nameA).map((m) => m.group(0)!).toList();
    final tokensB = tokenRegex.allMatches(nameB).map((m) => m.group(0)!).toList();

    final count = tokensA.length < tokensB.length ? tokensA.length : tokensB.length;
    for (int i = 0; i < count; i++) {
      final partA = tokensA[i];
      final partB = tokensB[i];
      final numA = int.tryParse(partA);
      final numB = int.tryParse(partB);
      if (numA != null && numB != null) {
        final cmp = numA.compareTo(numB);
        if (cmp != 0) return cmp;
      } else {
        final cmp = partA.compareTo(partB);
        if (cmp != 0) return cmp;
      }
    }
    return tokensA.length.compareTo(tokensB.length);
  }

  Future<void> _togglePlayPause() async {
    if (_tracks.isEmpty) {
      await _pickFolder();
      return;
    }
    if (_isPlaying) {
      await _player.pause();
      await _savePlaybackState();
    } else {
      if (_player.processingState == ProcessingState.completed) {
        await _player.seek(Duration.zero, index: 0);
      }
      await _player.play();
    }
  }

  Future<void> _skipBy(Duration delta) async {
    if (_tracks.isEmpty) return;
    final total = _duration.inMilliseconds > 0
        ? _duration
        : (_currentTrack?.duration ?? Duration.zero);

    var target = _player.position + delta;
    if (target < Duration.zero) {
      target = Duration.zero;
    } else if (total > Duration.zero && target > total) {
      target = total;
    }
    await _player.seek(target);
    await _savePlaybackState();
  }

  Future<void> _selectSpeed(double speed) async {
    setState(() => _playbackSpeed = speed);
    await _player.setSpeed(speed);
    await _savePlaybackState();
  }

  Future<void> _playChapterAt(int index) async {
    if (index < 0 || index >= _tracks.length) return;
    await _player.seek(Duration.zero, index: index);
    await _player.play();
    await _savePlaybackState();
  }

  AudiobookTrack? get _currentTrack =>
      _tracks.isNotEmpty && _currentIndex < _tracks.length
          ? _tracks[_currentIndex]
          : null;

  void _showMessage(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg, style: const TextStyle(color: Colors.white)),
        backgroundColor: const Color(0xFF1F1F28),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  String _formatDuration(Duration d) {
    final totalSeconds = d.inSeconds.abs();
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final track = _currentTrack;
    final effectiveDuration = _duration.inMilliseconds > 0
        ? _duration
        : (track?.duration ?? const Duration(seconds: 1));
    final maxMs = effectiveDuration.inMilliseconds.toDouble().clamp(1.0, double.infinity);
    final currentMs = (_dragSeekMs ?? _position.inMilliseconds.toDouble()).clamp(0.0, maxMs);
    final remaining = Duration(milliseconds: (maxMs - currentMs).round());

    return Scaffold(
      backgroundColor: const Color(0xFF0A0A0F),
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Full-screen blurred cover art backdrop
          _BlurredCoverBackdrop(coverBytes: _coverArtBytes),

          // Main Liquid Glass interface
          SafeArea(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final artSize = (constraints.maxWidth * 0.68).clamp(180.0, 290.0);
                return Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  child: Column(
                    children: [
                      _buildTopBar(),
                      const Spacer(flex: 2),

                      // Hero Cover Art with subtle Apple Music scale animation
                      AnimatedScale(
                        scale: _isPlaying ? 1.0 : 0.93,
                        duration: const Duration(milliseconds: 350),
                        curve: Curves.easeOutCubic,
                        child: _ArtworkHeroCard(
                          size: artSize,
                          coverBytes: _coverArtBytes,
                          isScanning: _isScanning,
                        ),
                      ),
                      const Spacer(flex: 2),

                      // Track / Book Metadata
                      _buildTitleSection(track),
                      const SizedBox(height: 18),

                      // Liquid Glass Player Control Deck
                      LiquidGlassPanel(
                        borderRadius: 30,
                        padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Slider(
                              value: currentMs,
                              min: 0,
                              max: maxMs,
                              onChanged: _tracks.isEmpty
                                  ? null
                                  : (value) => setState(() => _dragSeekMs = value),
                              onChangeEnd: _tracks.isEmpty
                                  ? null
                                  : (value) async {
                                      setState(() => _dragSeekMs = null);
                                      await _player.seek(
                                        Duration(milliseconds: value.round()),
                                      );
                                      await _savePlaybackState();
                                    },
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                              child: Row(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: [
                                  Text(
                                    _formatDuration(
                                      Duration(milliseconds: currentMs.round()),
                                    ),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: Colors.white.withValues(alpha: 0.72),
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                    ),
                                  ),
                                  Text(
                                    '-${_formatDuration(remaining)}',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: Colors.white.withValues(alpha: 0.72),
                                      fontFeatures: const [FontFeature.tabularFigures()],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 14),

                            // Transport Row: Prev, -15s, Play/Pause, +30s, Next
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: [
                                _GlassIconButton(
                                  icon: Icons.skip_previous_rounded,
                                  size: 44,
                                  iconSize: 26,
                                  tooltip: 'Previous Chapter',
                                  onPressed: (_tracks.isNotEmpty && _currentIndex > 0)
                                      ? () => _playChapterAt(_currentIndex - 1)
                                      : null,
                                ),
                                _SkipPillButton(
                                  seconds: -15,
                                  onPressed: _tracks.isNotEmpty
                                      ? () => _skipBy(const Duration(seconds: -15))
                                      : null,
                                ),
                                _GlassPlayButton(
                                  isPlaying: _isPlaying,
                                  isLoading: _isScanning,
                                  onPressed: _togglePlayPause,
                                ),
                                _SkipPillButton(
                                  seconds: 30,
                                  onPressed: _tracks.isNotEmpty
                                      ? () => _skipBy(const Duration(seconds: 30))
                                      : null,
                                ),
                                _GlassIconButton(
                                  icon: Icons.skip_next_rounded,
                                  size: 44,
                                  iconSize: 26,
                                  tooltip: 'Next Chapter',
                                  onPressed: (_tracks.isNotEmpty &&
                                          _currentIndex < _tracks.length - 1)
                                      ? () => _playChapterAt(_currentIndex + 1)
                                      : null,
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),

                            // Bottom Utility Bar: Speed + Chapters + Rescan
                            Row(
                              children: [
                                Expanded(
                                  child: _GlassActionChip(
                                    icon: Icons.speed_rounded,
                                    label: '${_playbackSpeed}x',
                                    onTap: _openSpeedSheet,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  flex: 2,
                                  child: _GlassActionChip(
                                    icon: Icons.format_list_bulleted_rounded,
                                    label: _tracks.isEmpty
                                        ? 'No Chapters'
                                        : 'Ch ${_currentIndex + 1} of ${_tracks.length}',
                                    onTap: _tracks.isNotEmpty ? _openChaptersSheet : null,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                _GlassIconButton(
                                  icon: Icons.refresh_rounded,
                                  size: 40,
                                  iconSize: 20,
                                  tooltip: 'Rescan Folder',
                                  onPressed: _currentFolder != null && !_isScanning
                                      ? () => _scanAndLoadFolder(
                                            _currentFolder!,
                                            resumeTrackPath: _currentTrack?.path,
                                            resumePosition: _player.position,
                                          )
                                      : null,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    final folderLabel = _currentFolder != null
        ? p.basename(_currentFolder!)
        : 'Select Audiobook Folder';

    return Row(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: _isScanning ? null : _pickFolder,
            child: LiquidGlassPanel(
              borderRadius: 999,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  const Icon(
                    Icons.folder_open_rounded,
                    size: 18,
                    color: Colors.white,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      folderLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Change',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: Colors.white.withValues(alpha: 0.65),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTitleSection(AudiobookTrack? track) {
    if (track == null) {
      return Column(
        children: [
          const Text(
            'Ready to Listen',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Tap the folder pill above to scan MP3, M4A, or M4B audiobooks',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              color: Colors.white.withValues(alpha: 0.68),
            ),
          ),
        ],
      );
    }

    return Column(
      children: [
        Text(
          track.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 21,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.3,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '${track.bookTitle} • ${track.author}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w500,
            color: Colors.white.withValues(alpha: 0.72),
          ),
        ),
      ],
    );
  }

  void _openSpeedSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: LiquidGlassPanel(
            borderRadius: 28,
            padding: const EdgeInsets.all(20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                const SizedBox(height: 16),
                const Text(
                  'Playback Speed',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  children: _speedOptions.map((speed) {
                    final selected = (_playbackSpeed - speed).abs() < 0.01;
                    return ChoiceChip(
                      label: Text('${speed}x'),
                      selected: selected,
                      showCheckmark: false,
                      selectedColor: Colors.white,
                      backgroundColor: Colors.white.withValues(alpha: 0.12),
                      side: BorderSide(
                        color: Colors.white.withValues(alpha: selected ? 0.9 : 0.2),
                      ),
                      labelStyle: TextStyle(
                        color: selected ? Colors.black : Colors.white,
                        fontWeight: FontWeight.w600,
                      ),
                      onSelected: (_) {
                        _selectSpeed(speed);
                        Navigator.of(context).pop();
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 8),
              ],
            ),
          ),
        );
      },
    );
  }

  void _openChaptersSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) {
        return DraggableScrollableSheet(
          initialChildSize: 0.62,
          minChildSize: 0.35,
          maxChildSize: 0.88,
          expand: false,
          builder: (context, scrollController) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 14),
              child: LiquidGlassPanel(
                borderRadius: 28,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Column(
                  children: [
                    Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Chapters (${_tracks.length})',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Expanded(
                      child: ListView.separated(
                        controller: scrollController,
                        itemCount: _tracks.length,
                        separatorBuilder: (_, __) => Divider(
                          height: 1,
                          color: Colors.white.withValues(alpha: 0.08),
                        ),
                        itemBuilder: (context, index) {
                          final item = _tracks[index];
                          final isCurrent = index == _currentIndex;
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            leading: Container(
                              width: 34,
                              height: 34,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: isCurrent
                                    ? Colors.white
                                    : Colors.white.withValues(alpha: 0.12),
                              ),
                              child: isCurrent
                                  ? Icon(
                                      _isPlaying
                                          ? Icons.graphic_eq_rounded
                                          : Icons.play_arrow_rounded,
                                      size: 18,
                                      color: Colors.black,
                                    )
                                  : Text(
                                      '${index + 1}',
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: Colors.white,
                                      ),
                                    ),
                            ),
                            title: Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: isCurrent
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: Colors.white,
                              ),
                            ),
                            trailing: item.duration != null
                                ? Text(
                                    _formatDuration(item.duration!),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Colors.white.withValues(alpha: 0.6),
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  )
                                : null,
                            onTap: () {
                              Navigator.of(context).pop();
                              _playChapterAt(index);
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _BlurredCoverBackdrop extends StatelessWidget {
  final Uint8List? coverBytes;

  const _BlurredCoverBackdrop({required this.coverBytes});

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 600),
          child: coverBytes != null
              ? Image.memory(
                  coverBytes!,
                  key: ValueKey<int>(coverBytes!.length),
                  fit: BoxFit.cover,
                  width: double.infinity,
                  height: double.infinity,
                )
              : Container(
                  key: const ValueKey<String>('default_bg'),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        Color(0xFF1E2246),
                        Color(0xFF3B1D4A),
                        Color(0xFF10131E),
                      ],
                    ),
                  ),
                ),
        ),
        BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 75, sigmaY: 75),
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Colors.black.withValues(alpha: 0.36),
                  Colors.black.withValues(alpha: 0.56),
                  Colors.black.withValues(alpha: 0.80),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ArtworkHeroCard extends StatelessWidget {
  final double size;
  final Uint8List? coverBytes;
  final bool isScanning;

  const _ArtworkHeroCard({
    required this.size,
    required this.coverBytes,
    required this.isScanning,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.48),
            blurRadius: 36,
            offset: const Offset(0, 18),
          ),
        ],
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.22),
          width: 1,
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(25),
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (coverBytes != null)
              Image.memory(coverBytes!, fit: BoxFit.cover)
            else
              Container(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Colors.white.withValues(alpha: 0.16),
                      Colors.white.withValues(alpha: 0.05),
                    ],
                  ),
                ),
                child: Icon(
                  Icons.menu_book_rounded,
                  size: size * 0.34,
                  color: Colors.white.withValues(alpha: 0.72),
                ),
              ),
            if (isScanning)
              BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                child: Container(
                  color: Colors.black.withValues(alpha: 0.35),
                  alignment: Alignment.center,
                  child: const CircularProgressIndicator(color: Colors.white),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class LiquidGlassPanel extends StatelessWidget {
  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry padding;

  const LiquidGlassPanel({
    super.key,
    required this.child,
    this.borderRadius = 24,
    this.padding = EdgeInsets.zero,
  });

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(borderRadius),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
        child: Container(
          padding: padding,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(borderRadius),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Colors.white.withValues(alpha: 0.18),
                Colors.white.withValues(alpha: 0.07),
              ],
            ),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.24),
              width: 1.0,
            ),
          ),
          child: child,
        ),
      ),
    );
  }
}

class _GlassPlayButton extends StatelessWidget {
  final bool isPlaying;
  final bool isLoading;
  final VoidCallback onPressed;

  const _GlassPlayButton({
    required this.isPlaying,
    required this.isLoading,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: isLoading ? null : onPressed,
      child: Container(
        width: 68,
        height: 68,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Colors.white.withValues(alpha: 0.96),
              Colors.white.withValues(alpha: 0.80),
            ],
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.white.withValues(alpha: 0.25),
              blurRadius: 18,
              spreadRadius: 1,
            ),
          ],
        ),
        child: Icon(
          isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          size: 38,
          color: const Color(0xFF0E0E14),
        ),
      ),
    );
  }
}

class _SkipPillButton extends StatelessWidget {
  final int seconds;
  final VoidCallback? onPressed;

  const _SkipPillButton({
    required this.seconds,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final isBackward = seconds < 0;
    final label = '${seconds.abs()}s';
    final opacity = onPressed == null ? 0.35 : 1.0;

    return Opacity(
      opacity: opacity,
      child: GestureDetector(
        onTap: onPressed,
        child: Container(
          width: 54,
          height: 54,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white.withValues(alpha: 0.14),
            border: Border.all(color: Colors.white.withValues(alpha: 0.22)),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                isBackward ? Icons.replay_rounded : Icons.forward_30_rounded,
                size: isBackward ? 20 : 22,
                color: Colors.white,
              ),
              if (isBackward)
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: Colors.white,
                    height: 1.0,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _GlassIconButton extends StatelessWidget {
  final IconData icon;
  final double size;
  final double iconSize;
  final String tooltip;
  final VoidCallback? onPressed;

  const _GlassIconButton({
    required this.icon,
    required this.size,
    required this.iconSize,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Opacity(
        opacity: onPressed == null ? 0.35 : 1.0,
        child: InkWell(
          onTap: onPressed,
          borderRadius: BorderRadius.circular(999),
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white.withValues(alpha: 0.12),
              border: Border.all(color: Colors.white.withValues(alpha: 0.18)),
            ),
            child: Icon(icon, size: iconSize, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

class _GlassActionChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback? onTap;

  const _GlassActionChip({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: onTap == null ? 0.4 : 1.0,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            color: Colors.white.withValues(alpha: 0.12),
            border: Border.all(color: Colors.white.withValues(alpha: 0.20)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: Colors.white),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

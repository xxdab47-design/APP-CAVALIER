// ============================================
// MAVERICK AUDIO - V8
// Local + DLNA Cast | Spotify Connect | Apple Music
// ============================================

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:async';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_session/audio_session.dart';
import 'package:file_picker/file_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'package:app_links/app_links.dart';
import 'package:network_info_plus/network_info_plus.dart';

// ─────────────────────────────────────────────
// CONFIG SPOTIFY
// ─────────────────────────────────────────────
const kClientId = 'a57ec5ef617242dcadb7068aa85185a7';
const kRedirectUri = 'maverick://callback';
const kScopes =
    'user-read-playback-state user-modify-playback-state user-read-currently-playing';

// ─────────────────────────────────────────────
// MAIN
// ─────────────────────────────────────────────
void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final session = await AudioSession.instance;
  await session.configure(const AudioSessionConfiguration.music());
  runApp(const MaverickApp());
}

// ─────────────────────────────────────────────
// APP
// ─────────────────────────────────────────────
class MaverickApp extends StatelessWidget {
  const MaverickApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Maverick Audio',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0A0A0A),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF1DB954),
          surface: Color(0xFF181818),
        ),
      ),
      home: const MainScreen(),
    );
  }
}

// ─────────────────────────────────────────────
// ÉCRAN PRINCIPAL — 3 onglets
// ─────────────────────────────────────────────
class MainScreen extends StatefulWidget {
  const MainScreen({super.key});

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _tab,
        children: const [
          LocalPlayerPage(),
          SpotifyPage(),
          AppleMusicPage(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        backgroundColor: const Color(0xFF121212),
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder),
            label: 'Local',
          ),
          NavigationDestination(
            icon: Icon(Icons.speaker_outlined),
            selectedIcon: Icon(Icons.speaker),
            label: 'Spotify',
          ),
          NavigationDestination(
            icon: Icon(Icons.music_note_outlined),
            selectedIcon: Icon(Icons.music_note),
            label: 'Apple Music',
          ),
        ],
      ),
    );
  }
}

// ═══════════════════════════════════════════════
// SERVICE DLNA — Serveur HTTP + SOAP vers Maverick
// ═══════════════════════════════════════════════
class DlnaService {
  HttpServer? _httpServer;
  String? _servedFilePath;
  String? _deviceControlUrl;
  int _serverPort = 8765;

  // ── Scan SSDP pour trouver le Maverick
  Future<String?> scanForRenderer() async {
    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      const ssdpAddr = '239.255.255.250';
      const ssdpPort = 1900;

      final message =
          'M-SEARCH * HTTP/1.1\r\n'
          'HOST: $ssdpAddr:$ssdpPort\r\n'
          'MAN: "ssdp:discover"\r\n'
          'MX: 3\r\n'
          'ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'
          '\r\n';

      socket.send(message.codeUnits, InternetAddress(ssdpAddr), ssdpPort);

      String? foundUrl;
      final completer = Completer<String?>();

      socket.listen((event) {
        if (event == RawSocketEvent.read) {
          final datagram = socket.receive();
          if (datagram != null) {
            final response = String.fromCharCodes(datagram.data);
            final match = RegExp(
              r'LOCATION:\s*(http[^\r\n]+)',
              caseSensitive: false,
            ).firstMatch(response);
            if (match != null && !completer.isCompleted) {
              foundUrl = match.group(1)?.trim();
              completer.complete(foundUrl);
            }
          }
        }
      });

      // Timeout 5 secondes
      Future.delayed(const Duration(seconds: 5), () {
        if (!completer.isCompleted) completer.complete(null);
        socket.close();
      });

      final result = await completer.future;
      socket.close();
      return result;
    } catch (_) {
      return null;
    }
  }

  // ── Récupère l'URL de contrôle AVTransport depuis la description XML
  Future<String?> getControlUrl(String deviceDescUrl) async {
    try {
      final res = await http.get(Uri.parse(deviceDescUrl))
          .timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) return null;

      final body = res.body;
      // Cherche le controlURL pour AVTransport
      final match = RegExp(
        r'<serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>.*?<controlURL>([^<]+)</controlURL>',
        dotAll: true,
      ).firstMatch(body);

      if (match != null) {
        final path = match.group(1)!.trim();
        final base = Uri.parse(deviceDescUrl);
        return '${base.scheme}://${base.host}:${base.port}$path';
      }
    } catch (_) {}
    return null;
  }

  // ── Démarre le serveur HTTP local pour servir le fichier
  Future<String?> startFileServer(String filePath) async {
    await _httpServer?.close();
    _servedFilePath = filePath;

    try {
      _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, _serverPort);
      _httpServer!.listen((request) async {
        if (_servedFilePath != null) {
          final file = File(_servedFilePath!);
          if (await file.exists()) {
            request.response.headers.contentType =
                ContentType('audio', 'mpeg');
            request.response.headers.add('Accept-Ranges', 'bytes');
            await request.response.addStream(file.openRead());
          } else {
            request.response.statusCode = 404;
          }
        }
        await request.response.close();
      });

      // Récupère l'IP locale du téléphone
      final info = NetworkInfo();
      final ip = await info.getWifiIP();
      if (ip == null) return null;

      return 'http://$ip:$_serverPort/audio';
    } catch (_) {
      return null;
    }
  }

  // ── Envoie le fichier à l'enceinte via DLNA
  Future<bool> castToDevice({
    required String controlUrl,
    required String fileUrl,
    required String fileName,
  }) async {
    try {
      // 1. Stop d'abord
      await _sendSoap(controlUrl, 'Stop', '''
        <InstanceID>0</InstanceID>
        <Speed>1</Speed>''');

      await Future.delayed(const Duration(milliseconds: 300));

      // 2. SetAVTransportURI
      final setUri = await _sendSoap(controlUrl, 'SetAVTransportURI', '''
        <InstanceID>0</InstanceID>
        <CurrentURI>$fileUrl</CurrentURI>
        <CurrentURIMetaData>&lt;DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"&gt;&lt;item id="0" parentID="-1" restricted="1"&gt;&lt;dc:title&gt;$fileName&lt;/dc:title&gt;&lt;upnp:class&gt;object.item.audioItem.musicTrack&lt;/upnp:class&gt;&lt;res protocolInfo="http-get:*:audio/mpeg:*"&gt;$fileUrl&lt;/res&gt;&lt;/item&gt;&lt;/DIDL-Lite&gt;</CurrentURIMetaData>''');

      if (!setUri) return false;

      await Future.delayed(const Duration(milliseconds: 500));

      // 3. Play
      return await _sendSoap(controlUrl, 'Play', '''
        <InstanceID>0</InstanceID>
        <Speed>1</Speed>''');
    } catch (_) {
      return false;
    }
  }

  Future<bool> _sendSoap(String controlUrl, String action, String params) async {
    try {
      final xml = '''<?xml version="1.0" encoding="utf-8"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:$action xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">
      $params
    </u:$action>
  </s:Body>
</s:Envelope>''';

      final res = await http.post(
        Uri.parse(controlUrl),
        headers: {
          'Content-Type': 'text/xml; charset="utf-8"',
          'SOAPAction': '"urn:schemas-upnp-org:service:AVTransport:1#$action"',
        },
        body: xml,
      ).timeout(const Duration(seconds: 5));

      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopServer() async {
    await _httpServer?.close();
    _httpServer = null;
  }
}

// ═══════════════════════════════════════════════
// PAGE 1 — LECTEUR LOCAL + DLNA
// ═══════════════════════════════════════════════
class LocalPlayerPage extends StatefulWidget {
  const LocalPlayerPage({super.key});

  @override
  State<LocalPlayerPage> createState() => _LocalPlayerPageState();
}

class _LocalPlayerPageState extends State<LocalPlayerPage> {
  final AudioPlayer _player = AudioPlayer();
  final DlnaService _dlna = DlnaService();

  String nowPlaying = 'Aucun fichier chargé';
  bool isPlaying = false;
  double volume = 0.8;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  List<Map<String, String>> recentFiles = [];

  // DLNA
  String? _currentFilePath;
  String? _dlnaControlUrl;
  String? _dlnaDeviceUrl;
  bool _dlnaConnected = false;
  bool _dlnaScanning = false;
  bool _casting = false;
  bool _isCasting = false;

  @override
  void initState() {
    super.initState();
    _initPlayer();
    _loadRecents();
    _autoScanDlna();
  }

  void _initPlayer() {
    _player.positionStream.listen((pos) {
      if (mounted) setState(() => _position = pos);
    });
    _player.durationStream.listen((dur) {
      if (mounted) setState(() => _duration = dur ?? Duration.zero);
    });
    _player.playerStateStream.listen((state) {
      if (mounted) {
        setState(() {
          isPlaying = state.playing;
          if (state.processingState == ProcessingState.completed) {
            isPlaying = false;
            _position = Duration.zero;
          }
        });
      }
    });
  }

  // ── Scan DLNA au démarrage
  Future<void> _autoScanDlna() async {
    setState(() => _dlnaScanning = true);
    try {
      final deviceDescUrl = await _dlna.scanForRenderer();
      if (deviceDescUrl != null) {
        final controlUrl = await _dlna.getControlUrl(deviceDescUrl);
        if (controlUrl != null && mounted) {
          setState(() {
            _dlnaDeviceUrl = deviceDescUrl;
            _dlnaControlUrl = controlUrl;
            _dlnaConnected = true;
          });
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _dlnaScanning = false);
  }

  // ── Envoyer le fichier vers le Maverick
  Future<void> _castToDlna() async {
    if (_currentFilePath == null) {
      _showSnack('Charge un fichier d\'abord', isError: true);
      return;
    }
    if (_dlnaControlUrl == null) {
      _showSnack('Maverick non détecté — relance le scan', isError: true);
      return;
    }

    setState(() => _casting = true);

    try {
      // Stop la lecture locale
      await _player.pause();

      // Démarre le serveur HTTP local
      final fileUrl = await _dlna.startFileServer(_currentFilePath!);
      if (fileUrl == null) {
        _showSnack('Erreur réseau — vérifie le WiFi', isError: true);
        return;
      }

      // Envoie vers le Maverick
      final success = await _dlna.castToDevice(
        controlUrl: _dlnaControlUrl!,
        fileUrl: fileUrl,
        fileName: nowPlaying,
      );

      if (success) {
        setState(() => _isCasting = true);
        _showSnack('🔊 Lecture sur le Maverick !');
      } else {
        _showSnack('Echec de l\'envoi vers le Maverick', isError: true);
      }
    } finally {
      if (mounted) setState(() => _casting = false);
    }
  }

  // ── Arrêter le cast
  Future<void> _stopCast() async {
    if (_dlnaControlUrl != null) {
      await _dlna._sendSoap(_dlnaControlUrl!, 'Stop', '<InstanceID>0</InstanceID>');
    }
    await _dlna.stopServer();
    setState(() => _isCasting = false);
    _showSnack('Cast arrêté');
  }

  Future<void> _loadRecents() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList('recents') ?? [];
    setState(() {
      recentFiles = list.map((e) {
        final parts = e.split('||');
        return {'name': parts[0], 'path': parts[1]};
      }).toList();
    });
  }

  Future<void> _saveRecent(String name, String path) async {
    final prefs = await SharedPreferences.getInstance();
    final entry = '$name||$path';
    final list = prefs.getStringList('recents') ?? [];
    list.removeWhere((e) => e.contains(path));
    list.insert(0, entry);
    if (list.length > 10) list.removeLast();
    await prefs.setStringList('recents', list);
    _loadRecents();
  }

  Future<void> pickFile() async {
    final result = await FilePicker.platform.pickFiles(type: FileType.audio);
    if (result != null && result.files.single.path != null) {
      final path = result.files.single.path!;
      final name = result.files.single.name;
      await _loadAndPlay(path, name);
      _saveRecent(name, path);
    }
  }

  Future<void> _loadAndPlay(String path, String name) async {
    try {
      // Si on castait, arrête d'abord
      if (_isCasting) await _stopCast();
      await _player.setFilePath(path);
      setState(() {
        nowPlaying = name;
        _currentFilePath = path;
        _isCasting = false;
      });
      await _player.play();
    } catch (_) {
      _showSnack('Impossible de lire ce fichier', isError: true);
    }
  }

  Future<void> playStream(String url, String title) async {
    try {
      await _player.setUrl(url);
      setState(() {
        nowPlaying = title;
        _currentFilePath = null;
      });
      await _player.play();
      _saveRecent(title, url);
    } catch (_) {
      _showSnack('Impossible de lire ce stream', isError: true);
    }
  }

  void _showSnack(String msg, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor:
      isError ? Colors.red[800] : const Color(0xFF1DB954),
      duration: const Duration(seconds: 2),
    ));
  }

  Future<void> togglePlay() async {
    if (_isCasting) {
      // Contrôle DLNA
      if (isPlaying) {
        await _dlna._sendSoap(_dlnaControlUrl!, 'Pause',
            '<InstanceID>0</InstanceID>');
      } else {
        await _dlna._sendSoap(_dlnaControlUrl!, 'Play',
            '<InstanceID>0</InstanceID><Speed>1</Speed>');
      }
      setState(() => isPlaying = !isPlaying);
    } else {
      if (isPlaying) {
        await _player.pause();
      } else {
        if (_duration == Duration.zero) {
          await pickFile();
        } else {
          await _player.play();
        }
      }
    }
  }

  Future<void> seekTo(double val) async {
    if (_duration.inSeconds == 0) return;
    await _player.seek(Duration(seconds: (val * _duration.inSeconds).toInt()));
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  double get _progress => (_duration.inSeconds > 0)
      ? (_position.inSeconds / _duration.inSeconds).clamp(0.0, 1.0)
      : 0.0;

  @override
  void dispose() {
    _player.dispose();
    _dlna.stopServer();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          _header(),
          // Bannière cast actif
          if (_isCasting) _castingBanner(),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Column(
                children: [
                  const SizedBox(height: 20),
                  _artwork(),
                  const SizedBox(height: 20),
                  Text(nowPlaying,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 6),
                  Text(
                    _isCasting ? '🔊 Lecture sur Maverick' : '📱 Lecture locale',
                    style: TextStyle(
                        fontSize: 12,
                        color: _isCasting
                            ? const Color(0xFF1DB954)
                            : Colors.grey),
                  ),
                  const SizedBox(height: 16),
                  if (!_isCasting) _progressBar(),
                  const SizedBox(height: 20),
                  _controls(),
                  const SizedBox(height: 20),
                  _volumeBar(),
                  const SizedBox(height: 28),
                  _dlnaSection(),
                  const SizedBox(height: 20),
                  _quickActions(),
                  if (recentFiles.isNotEmpty) ...[
                    const SizedBox(height: 28),
                    _recents(),
                  ],
                  const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _header() => Padding(
    padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
    child: Row(
      children: [
        const Text('Maverick Audio',
            style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.bold,
                letterSpacing: 1.2)),
        const Spacer(),
        _badge('LOCAL', const Color(0xFF1DB954)),
      ],
    ),
  );

  Widget _castingBanner() => Container(
    color: const Color(0xFF1DB954).withOpacity(0.15),
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    child: Row(
      children: [
        const Icon(Icons.speaker, color: Color(0xFF1DB954), size: 18),
        const SizedBox(width: 8),
        const Expanded(
          child: Text('Lecture en cours sur le Maverick',
              style: TextStyle(
                  color: Color(0xFF1DB954), fontSize: 13)),
        ),
        GestureDetector(
          onTap: _stopCast,
          child: const Text('Arrêter',
              style: TextStyle(
                  color: Color(0xFF1DB954),
                  fontSize: 12,
                  fontWeight: FontWeight.bold)),
        ),
      ],
    ),
  );

  Widget _artwork() => AnimatedContainer(
    duration: const Duration(milliseconds: 300),
    width: 200,
    height: 200,
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          (_isCasting
              ? Colors.blueAccent
              : const Color(0xFF1DB954))
              .withOpacity(isPlaying ? 0.3 : 0.1),
          const Color(0xFF191414).withOpacity(0.8),
        ],
      ),
      borderRadius: BorderRadius.circular(24),
      border: Border.all(
        color: (_isCasting ? Colors.blueAccent : const Color(0xFF1DB954))
            .withOpacity(isPlaying ? 0.5 : 0.15),
        width: 1.5,
      ),
      boxShadow: isPlaying
          ? [
        BoxShadow(
          color: (_isCasting
              ? Colors.blueAccent
              : const Color(0xFF1DB954))
              .withOpacity(0.2),
          blurRadius: 30,
          spreadRadius: 5,
        )
      ]
          : [],
    ),
    child: Icon(
      _isCasting
          ? Icons.speaker
          : (isPlaying ? Icons.graphic_eq : Icons.music_note_rounded),
      size: 80,
      color: Colors.white.withOpacity(isPlaying ? 0.6 : 0.2),
    ),
  );

  Widget _progressBar() => Column(
    children: [
      SliderTheme(
        data: SliderThemeData(
          trackHeight: 3,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
          activeTrackColor: const Color(0xFF1DB954),
          inactiveTrackColor: Colors.white12,
          thumbColor: Colors.white,
          overlayColor: const Color(0xFF1DB954).withOpacity(0.2),
        ),
        child: Slider(value: _progress, onChanged: seekTo),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(_fmt(_position),
                style: const TextStyle(fontSize: 12, color: Colors.grey)),
            Text(_fmt(_duration),
                style: const TextStyle(fontSize: 12, color: Colors.grey)),
          ],
        ),
      ),
    ],
  );

  Widget _controls() => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      IconButton(
        icon: const Icon(Icons.skip_previous_rounded, size: 40),
        color: Colors.white54,
        onPressed: () => _player.seek(Duration.zero),
      ),
      const SizedBox(width: 20),
      GestureDetector(
        onTap: togglePlay,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            color: _isCasting
                ? Colors.blueAccent
                : const Color(0xFF1DB954),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color: (_isCasting
                    ? Colors.blueAccent
                    : const Color(0xFF1DB954))
                    .withOpacity(isPlaying ? 0.5 : 0.2),
                blurRadius: isPlaying ? 20 : 8,
                spreadRadius: isPlaying ? 4 : 0,
              ),
            ],
          ),
          child: Icon(
            isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
            size: 38,
            color: Colors.black,
          ),
        ),
      ),
      const SizedBox(width: 20),
      IconButton(
        icon: const Icon(Icons.stop_rounded, size: 40),
        color: Colors.white54,
        onPressed: () async {
          if (_isCasting) {
            await _stopCast();
          } else {
            await _player.stop();
            setState(() => _position = Duration.zero);
          }
        },
      ),
    ],
  );

  Widget _volumeBar() => Row(
    children: [
      const Icon(Icons.volume_down, color: Colors.white38, size: 18),
      Expanded(
        child: Slider(
          value: volume,
          activeColor: Colors.white54,
          inactiveColor: Colors.white12,
          thumbColor: Colors.white,
          onChanged: (val) {
            setState(() => volume = val);
            _player.setVolume(val);
          },
        ),
      ),
      const Icon(Icons.volume_up, color: Colors.white38, size: 18),
      const SizedBox(width: 8),
      Text('${(volume * 100).toInt()}%',
          style: const TextStyle(fontSize: 12, color: Colors.grey)),
    ],
  );

  // ── Section DLNA/Cast
  Widget _dlnaSection() => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: _dlnaConnected
          ? Colors.blueAccent.withOpacity(0.08)
          : Colors.white.withOpacity(0.04),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(
        color: _dlnaConnected
            ? Colors.blueAccent.withOpacity(0.3)
            : Colors.white10,
      ),
    ),
    child: Column(
      children: [
        Row(
          children: [
            Icon(
              _dlnaConnected ? Icons.speaker : Icons.speaker_outlined,
              color: _dlnaConnected ? Colors.blueAccent : Colors.grey,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _dlnaConnected
                        ? 'Maverick détecté'
                        : (_dlnaScanning
                        ? 'Scan en cours...'
                        : 'Maverick non détecté'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: _dlnaConnected
                          ? Colors.blueAccent
                          : Colors.grey,
                    ),
                  ),
                  if (_dlnaConnected)
                    const Text('Prêt à recevoir la musique',
                        style: TextStyle(
                            fontSize: 11, color: Colors.white38)),
                ],
              ),
            ),
            if (_dlnaScanning)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              TextButton(
                onPressed: _autoScanDlna,
                style: TextButton.styleFrom(
                    foregroundColor: Colors.blueAccent),
                child: const Text('Scanner', style: TextStyle(fontSize: 12)),
              ),
          ],
        ),
        if (_dlnaConnected && !_isCasting) ...[
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: _casting ? null : _castToDlna,
              icon: _casting
                  ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: Colors.black))
                  : const Icon(Icons.cast, size: 16),
              label: Text(_casting
                  ? 'Envoi en cours...'
                  : 'Envoyer vers Maverick'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.blueAccent,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
              ),
            ),
          ),
        ],
        if (_isCasting) ...[
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _stopCast,
              icon: const Icon(Icons.stop, size: 16),
              label: const Text('Arrêter le cast'),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.red,
                side: const BorderSide(color: Colors.red),
              ),
            ),
          ),
        ],
      ],
    ),
  );

  Widget _quickActions() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text('Sources',
          style: TextStyle(
              fontSize: 13,
              color: Colors.grey,
              fontWeight: FontWeight.w500)),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: _ActionCard(
              icon: Icons.folder_open_rounded,
              label: 'Fichier local',
              color: const Color(0xFF1DB954),
              onTap: pickFile,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: _ActionCard(
              icon: Icons.radio_rounded,
              label: 'Radio / URL',
              color: Colors.blueAccent,
              onTap: _showUrlDialog,
            ),
          ),
        ],
      ),
    ],
  );

  Widget _recents() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Text('Récemment joués',
          style: TextStyle(
              fontSize: 13,
              color: Colors.grey,
              fontWeight: FontWeight.w500)),
      const SizedBox(height: 10),
      ...recentFiles.map((f) => _RecentTile(
        name: f['name']!,
        path: f['path']!,
        onTap: () => _loadAndPlay(f['path']!, f['name']!),
      )),
    ],
  );

  void _showUrlDialog() {
    final urlCtrl = TextEditingController();
    final titleCtrl = TextEditingController(text: 'Radio en ligne');
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1A1A1A),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      isScrollControlled: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(
          left: 24, right: 24, top: 24,
          bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Jouer un stream',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 20),
            TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(
                    labelText: 'Titre', border: OutlineInputBorder())),
            const SizedBox(height: 12),
            TextField(
                controller: urlCtrl,
                decoration: const InputDecoration(
                    labelText: 'URL du stream',
                    hintText: 'https://stream.example.com/radio.mp3',
                    border: OutlineInputBorder())),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF1DB954),
                    foregroundColor: Colors.black,
                    padding: const EdgeInsets.symmetric(vertical: 14)),
                onPressed: () {
                  Navigator.pop(ctx);
                  if (urlCtrl.text.isNotEmpty)
                    playStream(urlCtrl.text, titleCtrl.text);
                },
                child: const Text('Lire',
                    style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════
// PAGE 2 — SPOTIFY WEB API
// ═══════════════════════════════════════════════
class SpotifyPage extends StatefulWidget {
  const SpotifyPage({super.key});

  @override
  State<SpotifyPage> createState() => _SpotifyPageState();
}

class _SpotifyPageState extends State<SpotifyPage> {
  String? _accessToken;
  String? _refreshToken;
  DateTime? _tokenExpiry;
  String? _codeVerifier;
  StreamSubscription? _linkSub;

  String _trackName = '';
  String _artistName = '';
  String? _albumArtUrl;
  bool _isPlaying = false;
  int _volumePercent = 50;
  int _progressMs = 0;
  int _durationMs = 0;
  Timer? _pollTimer;

  List<Map<String, dynamic>> _devices = [];
  String? _activeDeviceId;
  String? _maverickDeviceId;

  bool _isLoading = false;
  String _statusMsg = 'Connecte-toi à Spotify';

  @override
  void initState() {
    super.initState();
    _loadTokens();
    _listenDeepLinks();
  }

  void _listenDeepLinks() {
    final appLinks = AppLinks();
    _linkSub = appLinks.uriLinkStream.listen((uri) {
      if (uri.scheme == 'maverick' && uri.host == 'callback') {
        final code = uri.queryParameters['code'];
        if (code != null) _exchangeCode(code);
      }
    });
  }

  String _generateVerifier() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  String _generateChallenge(String verifier) {
    final bytes = utf8.encode(verifier);
    final digest = sha256.convert(bytes);
    return base64UrlEncode(digest.bytes).replaceAll('=', '');
  }

  Future<void> _login() async {
    setState(() {
      _isLoading = true;
      _statusMsg = 'Ouverture de Spotify...';
    });
    _codeVerifier = _generateVerifier();
    final challenge = _generateChallenge(_codeVerifier!);
    final authUrl = Uri.https('accounts.spotify.com', '/authorize', {
      'client_id': kClientId,
      'response_type': 'code',
      'redirect_uri': kRedirectUri,
      'code_challenge_method': 'S256',
      'code_challenge': challenge,
      'scope': kScopes,
    });
    await launchUrl(authUrl, mode: LaunchMode.externalApplication);
    setState(() => _isLoading = false);
  }

  Future<void> _exchangeCode(String code) async {
    setState(() {
      _isLoading = true;
      _statusMsg = 'Connexion en cours...';
    });
    try {
      final response = await http.post(
        Uri.parse('https://accounts.spotify.com/api/token'),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'grant_type': 'authorization_code',
          'code': code,
          'redirect_uri': kRedirectUri,
          'client_id': kClientId,
          'code_verifier': _codeVerifier!,
        },
      );
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        await _saveTokens(
            data['access_token'], data['refresh_token'], data['expires_in']);
        setState(() => _statusMsg = 'Connecté à Spotify ✓');
        _startPolling();
        _fetchDevices();
      } else {
        setState(() => _statusMsg = 'Erreur de connexion, réessaie');
      }
    } catch (_) {
      setState(() => _statusMsg = 'Erreur réseau');
    } finally {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _refreshAccessToken() async {
    if (_refreshToken == null) return;
    final response = await http.post(
      Uri.parse('https://accounts.spotify.com/api/token'),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'grant_type': 'refresh_token',
        'refresh_token': _refreshToken!,
        'client_id': kClientId,
      },
    );
    if (response.statusCode == 200) {
      final data = jsonDecode(response.body);
      await _saveTokens(data['access_token'],
          data['refresh_token'] ?? _refreshToken!, data['expires_in']);
    }
  }

  Future<void> _saveTokens(String access, String refresh, int expiresIn) async {
    final prefs = await SharedPreferences.getInstance();
    final expiry =
    DateTime.now().add(Duration(seconds: expiresIn)).toIso8601String();
    await prefs.setString('sp_access', access);
    await prefs.setString('sp_refresh', refresh);
    await prefs.setString('sp_expiry', expiry);
    setState(() {
      _accessToken = access;
      _refreshToken = refresh;
      _tokenExpiry = DateTime.parse(expiry);
    });
  }

  Future<void> _loadTokens() async {
    final prefs = await SharedPreferences.getInstance();
    final access = prefs.getString('sp_access');
    final refresh = prefs.getString('sp_refresh');
    final expiry = prefs.getString('sp_expiry');
    if (access != null && refresh != null && expiry != null) {
      setState(() {
        _accessToken = access;
        _refreshToken = refresh;
        _tokenExpiry = DateTime.parse(expiry);
        _statusMsg = 'Connecté à Spotify ✓';
      });
      _startPolling();
      _fetchDevices();
    }
  }

  Future<String?> _getValidToken() async {
    if (_accessToken == null) return null;
    if (_tokenExpiry != null &&
        DateTime.now()
            .isAfter(_tokenExpiry!.subtract(const Duration(seconds: 60)))) {
      await _refreshAccessToken();
    }
    return _accessToken;
  }

  Future<void> _fetchPlayerState() async {
    final token = await _getValidToken();
    if (token == null) return;
    final res = await http.get(
      Uri.parse('https://api.spotify.com/v1/me/player'),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (res.statusCode == 200 && res.body.isNotEmpty) {
      final data = jsonDecode(res.body);
      setState(() {
        _isPlaying = data['is_playing'] ?? false;
        _progressMs = data['progress_ms'] ?? 0;
        final item = data['item'];
        if (item != null) {
          _trackName = item['name'] ?? '';
          _durationMs = item['duration_ms'] ?? 0;
          final artists = item['artists'] as List?;
          _artistName = artists?.map((a) => a['name']).join(', ') ?? '';
          final images = item['album']?['images'] as List?;
          _albumArtUrl =
          images?.isNotEmpty == true ? images![0]['url'] : null;
        }
        final device = data['device'];
        if (device != null) {
          _activeDeviceId = device['id'];
          _volumePercent = device['volume_percent'] ?? 50;
        }
      });
    }
  }

  Future<void> _fetchDevices() async {
    final token = await _getValidToken();
    if (token == null) return;
    final res = await http.get(
      Uri.parse('https://api.spotify.com/v1/me/player/devices'),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body);
      final devices =
      List<Map<String, dynamic>>.from(data['devices'] ?? []);
      setState(() {
        _devices = devices;
        final maverick = devices.firstWhere(
              (d) =>
          (d['name'] as String).toLowerCase().contains('maverick') ||
              (d['name'] as String).toLowerCase().contains('cavalier'),
          orElse: () => {},
        );
        if (maverick.isNotEmpty) _maverickDeviceId = maverick['id'];
      });
    }
  }

  Future<void> _transferToDevice(String deviceId) async {
    final token = await _getValidToken();
    if (token == null) return;
    await http.put(
      Uri.parse('https://api.spotify.com/v1/me/player'),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'device_ids': [deviceId], 'play': true}),
    );
    setState(() => _activeDeviceId = deviceId);
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
      content: Text('Lecture transférée ✓'),
      backgroundColor: Color(0xFF1DB954),
      duration: Duration(seconds: 2),
    ));
  }

  Future<void> _togglePlay() async {
    final token = await _getValidToken();
    if (token == null) return;
    final endpoint = _isPlaying
        ? 'https://api.spotify.com/v1/me/player/pause'
        : 'https://api.spotify.com/v1/me/player/play';
    await http.put(Uri.parse(endpoint),
        headers: {'Authorization': 'Bearer $token'});
    setState(() => _isPlaying = !_isPlaying);
  }

  Future<void> _skipNext() async {
    final token = await _getValidToken();
    if (token == null) return;
    await http.post(Uri.parse('https://api.spotify.com/v1/me/player/next'),
        headers: {'Authorization': 'Bearer $token'});
    await Future.delayed(const Duration(milliseconds: 500));
    _fetchPlayerState();
  }

  Future<void> _skipPrev() async {
    final token = await _getValidToken();
    if (token == null) return;
    await http.post(
        Uri.parse('https://api.spotify.com/v1/me/player/previous'),
        headers: {'Authorization': 'Bearer $token'});
    await Future.delayed(const Duration(milliseconds: 500));
    _fetchPlayerState();
  }

  Future<void> _setVolume(int vol) async {
    final token = await _getValidToken();
    if (token == null) return;
    setState(() => _volumePercent = vol);
    await http.put(
      Uri.parse(
          'https://api.spotify.com/v1/me/player/volume?volume_percent=$vol'),
      headers: {'Authorization': 'Bearer $token'},
    );
  }

  void _startPolling() {
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(
        const Duration(seconds: 3), (_) => _fetchPlayerState());
    _fetchPlayerState();
  }

  Future<void> _logout() async {
    _pollTimer?.cancel();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('sp_access');
    await prefs.remove('sp_refresh');
    await prefs.remove('sp_expiry');
    setState(() {
      _accessToken = null;
      _refreshToken = null;
      _trackName = '';
      _artistName = '';
      _devices = [];
      _statusMsg = 'Connecte-toi à Spotify';
    });
  }

  bool get _isConnected => _accessToken != null;

  String _fmtMs(int ms) {
    final d = Duration(milliseconds: ms);
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _linkSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          children: [
            const SizedBox(height: 20),
            Row(
              children: [
                const Text('Spotify Connect',
                    style: TextStyle(
                        fontSize: 22, fontWeight: FontWeight.bold)),
                const Spacer(),
                _badge(_isConnected ? 'CONNECTÉ' : 'DÉCONNECTÉ',
                    _isConnected ? const Color(0xFF1DB954) : Colors.grey),
              ],
            ),
            const SizedBox(height: 28),
            if (_isConnected) ...[
              _nowPlayingSection(),
              const SizedBox(height: 24),
              _playerControlsSection(),
              const SizedBox(height: 20),
              _volumeSection(),
              const SizedBox(height: 28),
              _devicesSection(),
              const SizedBox(height: 20),
              TextButton.icon(
                onPressed: _logout,
                icon: const Icon(Icons.logout, size: 16),
                label: const Text('Se déconnecter'),
                style: TextButton.styleFrom(foregroundColor: Colors.grey),
              ),
            ] else
              _loginSection(),
            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }

  Widget _nowPlayingSection() => Column(
    children: [
      Container(
        width: 200,
        height: 200,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          color: Colors.white.withOpacity(0.06),
          image: _albumArtUrl != null
              ? DecorationImage(
              image: NetworkImage(_albumArtUrl!),
              fit: BoxFit.cover)
              : null,
        ),
        child: _albumArtUrl == null
            ? Icon(Icons.music_note_rounded,
            size: 60,
            color: Colors.white.withOpacity(0.15))
            : null,
      ),
      const SizedBox(height: 20),
      Text(
        _trackName.isEmpty ? 'Rien en cours de lecture' : _trackName,
        textAlign: TextAlign.center,
        style:
        const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
      ),
      if (_artistName.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(_artistName,
            style:
            const TextStyle(fontSize: 14, color: Colors.grey)),
      ],
      const SizedBox(height: 16),
      SliderTheme(
        data: const SliderThemeData(
          trackHeight: 3,
          thumbShape: RoundSliderThumbShape(enabledThumbRadius: 5),
          activeTrackColor: Color(0xFF1DB954),
          inactiveTrackColor: Colors.white12,
          thumbColor: Colors.white,
          overlayColor: Colors.transparent,
        ),
        child: Slider(
          value: _durationMs > 0
              ? (_progressMs / _durationMs).clamp(0.0, 1.0)
              : 0.0,
          onChanged: (_) {},
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(_fmtMs(_progressMs),
                style:
                const TextStyle(fontSize: 12, color: Colors.grey)),
            Text(_fmtMs(_durationMs),
                style:
                const TextStyle(fontSize: 12, color: Colors.grey)),
          ],
        ),
      ),
    ],
  );

  Widget _playerControlsSection() => Row(
    mainAxisAlignment: MainAxisAlignment.center,
    children: [
      IconButton(
        icon: const Icon(Icons.skip_previous_rounded, size: 40),
        color: Colors.white54,
        onPressed: _skipPrev,
      ),
      const SizedBox(width: 16),
      GestureDetector(
        onTap: _togglePlay,
        child: Container(
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            color: const Color(0xFF1DB954),
            shape: BoxShape.circle,
            boxShadow: [
              BoxShadow(
                color:
                const Color(0xFF1DB954).withOpacity(0.4),
                blurRadius: _isPlaying ? 20 : 8,
                spreadRadius: _isPlaying ? 4 : 0,
              ),
            ],
          ),
          child: Icon(
            _isPlaying
                ? Icons.pause_rounded
                : Icons.play_arrow_rounded,
            size: 38,
            color: Colors.black,
          ),
        ),
      ),
      const SizedBox(width: 16),
      IconButton(
        icon: const Icon(Icons.skip_next_rounded, size: 40),
        color: Colors.white54,
        onPressed: _skipNext,
      ),
    ],
  );

  Widget _volumeSection() => Row(
    children: [
      const Icon(Icons.volume_down, color: Colors.white38, size: 18),
      Expanded(
        child: Slider(
          value: _volumePercent.toDouble(),
          min: 0,
          max: 100,
          activeColor: const Color(0xFF1DB954),
          onChanged: (val) => _setVolume(val.toInt()),
        ),
      ),
      const Icon(Icons.volume_up, color: Colors.white38, size: 18),
      const SizedBox(width: 8),
      Text('$_volumePercent%',
          style: const TextStyle(fontSize: 12, color: Colors.grey)),
    ],
  );

  Widget _devicesSection() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        children: [
          const Text('Appareils',
              style: TextStyle(
                  fontSize: 13,
                  color: Colors.grey,
                  fontWeight: FontWeight.w500)),
          const Spacer(),
          TextButton.icon(
            onPressed: _fetchDevices,
            icon: const Icon(Icons.refresh, size: 14),
            label: const Text('Actualiser',
                style: TextStyle(fontSize: 12)),
            style: TextButton.styleFrom(
                foregroundColor: const Color(0xFF1DB954)),
          ),
        ],
      ),
      const SizedBox(height: 8),
      if (_devices.isEmpty)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.04),
              borderRadius: BorderRadius.circular(12)),
          child: const Text(
            'Aucun appareil trouvé.\nOuvre Spotify sur ton téléphone ou le Maverick.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey, fontSize: 13),
          ),
        )
      else
        ..._devices.map((device) => _DeviceTile(
          name: device['name'] ?? 'Appareil',
          type: device['type'] ?? 'Unknown',
          isActive: device['id'] == _activeDeviceId,
          isMaverick: device['id'] == _maverickDeviceId,
          onTap: () => _transferToDevice(device['id']),
        )),
    ],
  );

  Widget _loginSection() => Column(
    children: [
      Container(
        width: 160,
        height: 160,
        decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.04),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white10)),
        child: const Icon(Icons.speaker_rounded,
            size: 70, color: Colors.white12),
      ),
      const SizedBox(height: 24),
      Text(_statusMsg,
          style: const TextStyle(color: Colors.grey, fontSize: 14)),
      const SizedBox(height: 28),
      SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: _isLoading ? null : _login,
          icon: _isLoading
              ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                  strokeWidth: 2, color: Colors.black))
              : const Icon(Icons.login),
          label: Text(
              _isLoading ? 'Connexion...' : 'Se connecter avec Spotify'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF1DB954),
            foregroundColor: Colors.black,
            padding: const EdgeInsets.symmetric(vertical: 16),
            textStyle: const TextStyle(
                fontWeight: FontWeight.bold, fontSize: 15),
          ),
        ),
      ),
    ],
  );
}

// ═══════════════════════════════════════════════
// PAGE 3 — APPLE MUSIC
// ═══════════════════════════════════════════════
class AppleMusicPage extends StatelessWidget {
  const AppleMusicPage({super.key});

  Future<void> _openAppleMusic() async {
    // Essaie d'ouvrir l'app Apple Music
    final appUri = Uri.parse('music://');
    if (await canLaunchUrl(appUri)) {
      await launchUrl(appUri);
    } else {
      // Si pas installée, ouvre le Play Store
      await launchUrl(
        Uri.parse(
            'https://play.google.com/store/apps/details?id=com.apple.android.music'),
        mode: LaunchMode.externalApplication,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            const SizedBox(height: 20),
            Row(
              children: [
                const Text('Apple Music',
                    style: TextStyle(
                        fontSize: 22, fontWeight: FontWeight.bold)),
                const Spacer(),
                _badge('ANDROID', Colors.redAccent),
              ],
            ),
            const SizedBox(height: 40),

            // Logo Apple Music
            Container(
              width: 120,
              height: 120,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFFFC3C44), Color(0xFFFF2D55)],
                ),
                borderRadius: BorderRadius.circular(28),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFFFC3C44).withOpacity(0.4),
                    blurRadius: 20,
                    spreadRadius: 2,
                  ),
                ],
              ),
              child: const Icon(Icons.music_note,
                  size: 60, color: Colors.white),
            ),
            const SizedBox(height: 24),

            const Text(
              'Apple Music sur Android',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Apple Music est disponible sur Android mais ne permet pas le contrôle externe via SDK.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.grey, fontSize: 13),
            ),
            const SizedBox(height: 32),

            // Bouton ouvrir Apple Music
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _openAppleMusic,
                icon: const Icon(Icons.open_in_new),
                label: const Text('Ouvrir Apple Music'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFFC3C44),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  textStyle: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 15),
                ),
              ),
            ),
            const SizedBox(height: 32),

            // Instructions Spotify Connect pour Apple Music
            _infoCard(
              title: 'Utiliser avec le Maverick',
              icon: Icons.speaker,
              color: Colors.orangeAccent,
              steps: [
                'Ouvre Apple Music sur ton téléphone',
                'Lance une musique',
                'Appuie sur AirPlay/Cast 📡 en bas',
                'Sélectionne "Cavalier Maverick" dans la liste',
                'La musique sort de l\'enceinte',
              ],
            ),
            const SizedBox(height: 16),

            _infoCard(
              title: 'Abonnement requis',
              icon: Icons.info_outline,
              color: Colors.blueAccent,
              steps: [
                'Apple Music nécessite un abonnement (6,99€/mois)',
                'Essai gratuit disponible',
                'Fonctionne hors ligne avec téléchargements',
                '100 millions de titres disponibles',
              ],
            ),
            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }

  Widget _infoCard({
    required String title,
    required IconData icon,
    required Color color,
    required List<String> steps,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: color.withOpacity(0.06),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withOpacity(0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 8),
              Text(title,
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                      color: color)),
            ],
          ),
          const SizedBox(height: 12),
          ...steps.asMap().entries.map((e) => Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                      color: color.withOpacity(0.15),
                      shape: BoxShape.circle),
                  child: Center(
                    child: Text('${e.key + 1}',
                        style: TextStyle(
                            fontSize: 10,
                            color: color,
                            fontWeight: FontWeight.bold)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(e.value,
                      style: const TextStyle(
                          fontSize: 12, color: Colors.white60)),
                ),
              ],
            ),
          )),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────
// WIDGETS RÉUTILISABLES
// ─────────────────────────────────────────────
Widget _badge(String label, Color color) => Container(
  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
  decoration: BoxDecoration(
    color: color.withOpacity(0.15),
    borderRadius: BorderRadius.circular(20),
    border: Border.all(color: color.withOpacity(0.4)),
  ),
  child: Text(label,
      style: TextStyle(
          color: color, fontSize: 11, fontWeight: FontWeight.bold)),
);

class _ActionCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _ActionCard(
      {required this.icon,
        required this.label,
        required this.color,
        required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 18),
        decoration: BoxDecoration(
          color: color.withOpacity(0.08),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: color.withOpacity(0.25)),
        ),
        child: Column(
          children: [
            Icon(icon, color: color, size: 28),
            const SizedBox(height: 8),
            Text(label,
                style: TextStyle(
                    color: color,
                    fontSize: 12,
                    fontWeight: FontWeight.w600)),
          ],
        ),
      ),
    );
  }
}

class _RecentTile extends StatelessWidget {
  final String name;
  final String path;
  final VoidCallback onTap;

  const _RecentTile(
      {required this.name, required this.path, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final isUrl = path.startsWith('http');
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Container(
        width: 42,
        height: 42,
        decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.06),
            borderRadius: BorderRadius.circular(8)),
        child: Icon(
            isUrl ? Icons.radio_rounded : Icons.music_note_rounded,
            color: Colors.white38,
            size: 20),
      ),
      title: Text(name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13, color: Colors.white70)),
      subtitle: Text(isUrl ? 'Stream en ligne' : 'Fichier local',
          style: const TextStyle(fontSize: 11, color: Colors.white30)),
      onTap: onTap,
    );
  }
}

class _DeviceTile extends StatelessWidget {
  final String name;
  final String type;
  final bool isActive;
  final bool isMaverick;
  final VoidCallback onTap;

  const _DeviceTile(
      {required this.name,
        required this.type,
        required this.isActive,
        required this.isMaverick,
        required this.onTap});

  IconData get _icon {
    switch (type.toLowerCase()) {
      case 'smartphone': return Icons.smartphone;
      case 'computer': return Icons.computer;
      case 'speaker': return Icons.speaker;
      default: return Icons.devices;
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isActive
              ? const Color(0xFF1DB954).withOpacity(0.1)
              : Colors.white.withOpacity(0.04),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
              color: isActive
                  ? const Color(0xFF1DB954).withOpacity(0.5)
                  : Colors.white10),
        ),
        child: Row(
          children: [
            Icon(_icon,
                color: isActive ? const Color(0xFF1DB954) : Colors.white38,
                size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(name,
                      style: TextStyle(
                          color: isActive ? Colors.white : Colors.white70,
                          fontWeight: isActive
                              ? FontWeight.bold
                              : FontWeight.normal)),
                  if (isMaverick)
                    const Text('Cavalier Maverick détecté',
                        style: TextStyle(
                            fontSize: 11, color: Color(0xFF1DB954))),
                ],
              ),
            ),
            if (isActive)
              const Icon(Icons.volume_up,
                  color: Color(0xFF1DB954), size: 18)
            else
              const Icon(Icons.play_circle_outline,
                  color: Colors.white24, size: 18),
          ],
        ),
      ),
    );
  }
}
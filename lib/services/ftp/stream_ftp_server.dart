import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;

class FtpTransferFile {
  final String name;
  final String path;
  final int size;

  FtpTransferFile({
    required this.name,
    required this.path,
    required this.size,
  });
}

typedef FtpProgressCallback = void Function({
  required String filename,
  required int bytesTransferred,
  required int totalBytes,
  required double speedBytesPerSec,
});

/// High-performance, streaming RFC 959 FTP server implementation.
/// Designed for fast, reliable local device transfers of any file size (KB to multi-GB).
/// Solves the buffer overflow and premature 5-second socket termination in third-party libraries.
class StreamFtpServer {
  final int port;
  final String username;
  final String password;
  final String localIp;
  final Map<String, FtpTransferFile> _filesByName;
  final void Function(String message)? onLog;
  final void Function(int activeCount)? onClientsChanged;
  final FtpProgressCallback? onProgress;
  final void Function()? onTransferComplete;

  ServerSocket? _controlServer;
  final List<_ClientSession> _sessions = [];
  bool _isStopping = false;

  StreamFtpServer({
    required this.port,
    required this.username,
    required this.password,
    required this.localIp,
    required List<FtpTransferFile> files,
    this.onLog,
    this.onClientsChanged,
    this.onProgress,
    this.onTransferComplete,
  }) : _filesByName = {
          for (final f in files) ...{
            f.name: f,
            p.basename(f.path): f,
          }
        };

  int get activeClients => _sessions.where((s) => s.isAuthenticated).length;

  void _log(String msg) {
    onLog?.call('[StreamFTP] $msg');
  }

  Future<void> start() async {
    _isStopping = false;
    _controlServer = await ServerSocket.bind(
      InternetAddress.anyIPv4,
      port,
      shared: true,
    );
    _log('Server listening on port $port (IP: $localIp)');

    _controlServer!.listen(
      _handleClientConnect,
      onError: (err) => _log('Control server error: $err'),
      onDone: () => _log('Control server stopped'),
    );
  }

  void _handleClientConnect(Socket controlSocket) {
    if (_isStopping) {
      controlSocket.destroy();
      return;
    }

    final session = _ClientSession(
      server: this,
      socket: controlSocket,
    );
    _sessions.add(session);
    _log('Client connected from ${controlSocket.remoteAddress.address}:${controlSocket.remotePort}. Total clients: ${_sessions.length}');

    session.start().then((_) {
      _sessions.remove(session);
      _log('Client session ended. Remaining clients: ${_sessions.length}');
    });
  }

  Future<void> stop() async {
    _isStopping = true;
    for (final s in List.of(_sessions)) {
      await s.close();
    }
    _sessions.clear();
    await _controlServer?.close();
    _controlServer = null;
    _log('Server stopped');
  }

  FtpTransferFile? findFile(String rawName) {
    final clean = rawName.trim().replaceAll('"', '');
    final base = p.basename(clean);
    final found = _filesByName[clean] ?? _filesByName[base] ?? _filesByName['/$base'];
    if (found != null) return found;

    // Flexible fallback for URL-encoded or casing variations:
    for (final f in _filesByName.values) {
      if (f.name.toLowerCase() == clean.toLowerCase() ||
          p.basename(f.path).toLowerCase() == base.toLowerCase() ||
          Uri.decodeComponent(clean).toLowerCase() == f.name.toLowerCase()) {
        return f;
      }
    }

    return null;
  }
}

class _ClientSession {
  final StreamFtpServer server;
  final Socket socket;
  late final StreamSubscription _subscription;
  final Completer<void> _doneCompleter = Completer<void>();

  bool _authenticated = false;
  bool get isAuthenticated => _authenticated;

  void _setAuthenticated(bool value) {
    if (_authenticated == value) return;
    _authenticated = value;
    server.onClientsChanged?.call(server.activeClients);
  }

  String? enteredUser;
  ServerSocket? pasvServer;
  Socket? dataSocket;
  Completer<Socket?>? dataSocketCompleter;

  _ClientSession({required this.server, required this.socket});

  Future<void> start() async {
    // Send standard FTP greeting
    _send('220 QR Transfer Direct Engine Ready');

    final lineSplitter = utf8.decoder.bind(socket).transform(const LineSplitter());
    _subscription = lineSplitter.asyncMap(_handleLine).listen(
      (_) {},
      onError: (e) {
        server._log('Session socket error: $e');
        _cleanup();
      },
      onDone: _cleanup,
      cancelOnError: true,
    );

    return _doneCompleter.future;
  }

  void _send(String response) {
    try {
      server._log('FTP reply: ${response.substring(0, 3)}');
      socket.write('$response\r\n');
    } catch (_) {}
  }

  // Keep control events responsive while a file or listing is in flight.
  Future<void>? _transfer;

  Future<void> _runData(Future<void> Function() operation) async {
    try {
      await operation();
    } catch (_) {
      if (isAuthenticated) _send('426 Transfer aborted');
    } finally {
      _transfer = null;
    }
  }

  Future<void> _revoke() async {
    _setAuthenticated(false);
    await _closePasv();
    await _transfer;
  }

  Future<void> _handleLine(String rawLine) async {
    if (rawLine.isEmpty) return;
    final space = rawLine.indexOf(' ');
    final command = (space < 0 ? rawLine : rawLine.substring(0, space)).toUpperCase();
    final argument = space < 0 ? '' : rawLine.substring(space + 1);

    // Only negotiation and login commands are public. Never log arguments.
    const publicCommands = {'USER', 'PASS', 'AUTH', 'FEAT', 'SYST', 'NOOP', 'QUIT'};
    if (!isAuthenticated && !publicCommands.contains(command)) {
      _send('530 Login required');
      return;
    }

    if (_transfer != null && !{'USER', 'PASS', 'QUIT'}.contains(command)) {
      if (dataSocketCompleter != null) {
        _send('450 Transfer in progress');
        return;
      }
      // A fast receiver can request the next file just after 226 while the
      // previous listener is still closing. Finish cleanup before rebinding.
      await _transfer;
    }
    switch (command) {
      case 'USER':
        await _revoke();
        enteredUser = argument;
        _send('331 Password required');
        break;

      case 'PASS':
        final valid = server.username.isNotEmpty &&
            server.password.isNotEmpty &&
            enteredUser == server.username &&
            argument == server.password;
        enteredUser = null;
        if (valid) {
          _setAuthenticated(true);
        } else {
          await _revoke();
        }
        _send(valid ? '230 User logged in, proceed' : '530 Login failed');
        break;

      case 'AUTH':
        _send('502 Explicit TLS not enabled for local transfer');
        break;

      case 'TYPE':
        // Binary (I) or ASCII (A)
        _send('200 Type set to ${argument.toUpperCase()}');
        break;

      case 'SYST':
        _send('215 UNIX Type: L8');
        break;

      case 'FEAT':
        _send('211-Features:\r\n SIZE\r\n UTF8\r\n211 End');
        break;

      case 'PWD':
        _send('257 "/" is current directory');
        break;

      case 'CWD':
      case 'CDUP':
        _send('250 Directory changed to /');
        break;

      case 'NOOP':
        _send('200 OK');
        break;

      case 'SIZE':
        final file = server.findFile(argument);
        if (file != null) {
          _send('213 ${file.size}');
        } else {
          _send('550 File not found');
        }
        break;

      case 'PASV':
        await _handlePasv();
        break;

      case 'EPSV':
        await _handleEpsv();
        break;

      case 'RETR':
        _transfer = _runData(() => _handleRetr(argument));
        break;

      case 'LIST':
      case 'NLST':
        _transfer = _runData(_handleList);
        break;

      case 'QUIT':
        _send('221 Service closing control connection');
        await close();
        break;

      default:
        _send('502 Command not implemented: $command');
        break;
    }
  }

  Future<void> _handlePasv() async {
    await _closePasv();
    try {
      pasvServer = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      final pasvPort = pasvServer!.port;
      dataSocketCompleter = Completer<Socket?>();

      pasvServer!.listen((incoming) {
        final pending = dataSocketCompleter;
        if (!isAuthenticated || pending == null || pending.isCompleted ||
            incoming.remoteAddress != socket.remoteAddress) {
          incoming.destroy();
          return;
        }
        dataSocket = incoming;
        pending.complete(incoming);
      });

      // Format IP and Port: (h1,h2,h3,h4,p1,p2)
      final ipParts = server.localIp.split('.');
      final p1 = pasvPort >> 8;
      final p2 = pasvPort & 0xFF;
      _send('227 Entering Passive Mode (${ipParts.join(',')},$p1,$p2)');
    } catch (e) {
      server._log('Error establishing PASV: $e');
      _send('425 Can\'t open data connection');
    }
  }

  Future<void> _handleEpsv() async {
    await _closePasv();
    try {
      pasvServer = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      final pasvPort = pasvServer!.port;
      dataSocketCompleter = Completer<Socket?>();

      pasvServer!.listen((incoming) {
        final pending = dataSocketCompleter;
        if (!isAuthenticated || pending == null || pending.isCompleted ||
            incoming.remoteAddress != socket.remoteAddress) {
          incoming.destroy();
          return;
        }
        dataSocket = incoming;
        pending.complete(incoming);
      });

      _send('229 Entering Extended Passive Mode (|||$pasvPort|)');
    } catch (e) {
      server._log('Error establishing EPSV: $e');
      _send('425 Can\'t open data connection');
    }
  }

  Future<void> _handleList() async {
    if (dataSocketCompleter == null) {
      _send('425 Use PASV or EPSV first');
      return;
    }

    _send('150 Opening ASCII mode data connection for file list');

    try {
      final dSocket = await dataSocketCompleter!.future.timeout(const Duration(seconds: 10));
      if (dSocket == null || !isAuthenticated) return;
      final buffer = StringBuffer();
      for (final f in server._filesByName.values) {
        buffer.write('-rw-r--r-- 1 owner group ${f.size} Jan 01 00:00 ${f.name}\r\n');
      }
      dSocket.write(buffer.toString());
      await dSocket.flush();
      await dSocket.close();
      dSocket.destroy();
      if (isAuthenticated) _send('226 Transfer complete');
    } catch (e) {
      if (isAuthenticated) _send('426 Connection closed; transfer aborted');
    } finally {
      await _closePasv();
    }
  }

  Future<void> _handleRetr(String argument) async {
    final fileItem = server.findFile(argument);
    if (fileItem == null) {
      _send('550 File not found: $argument');
      await _closePasv();
      return;
    }

    final physicalFile = File(fileItem.path);
    final exists = await physicalFile.exists();
    if (!isAuthenticated) return;
    if (!exists) {
      _send('550 Physical file missing on disk: ${fileItem.name}');
      await _closePasv();
      return;
    }

    if (dataSocketCompleter == null) {
      _send('425 Use PASV or EPSV first');
      return;
    }

    final fileSize = fileItem.size;
    _send('150 Opening BINARY mode data connection for ${fileItem.name} ($fileSize bytes)');

    Socket? dSocket;
    try {
      dSocket = await dataSocketCompleter!.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => throw TimeoutException('Client did not connect to data port in time'),
      );

      if (dSocket == null || !isAuthenticated) return;
      final stopwatch = Stopwatch()..start();
      var transferred = 0;
      var lastReportTime = 0;
      var lastReportBytes = 0;

      // Stream file with backpressure and progress reporting
      final readStream = physicalFile.openRead().map((chunk) {
        transferred += chunk.length;

        final now = stopwatch.elapsedMilliseconds;
        if (now - lastReportTime >= 250) {
          final timeDelta = (now - lastReportTime) / 1000.0;
          final bytesDelta = transferred - lastReportBytes;
          final speed = timeDelta > 0 ? (bytesDelta / timeDelta) : 0.0;

          server.onProgress?.call(
            filename: fileItem.name,
            bytesTransferred: transferred,
            totalBytes: fileSize,
            speedBytesPerSec: speed,
          );

          lastReportTime = now;
          lastReportBytes = transferred;
        }
        return chunk;
      });

      await dSocket.addStream(readStream);

      // CRITICAL: Await full flush so every last byte is written to the TCP stack!
      await dSocket.flush();

      // Gracefully close the write side so client receives clean TCP FIN
      await dSocket.close();
      // Wait for receiver to acknowledge and consume all data packets
      await Future.delayed(const Duration(milliseconds: 120));
      dSocket = null;

      if (!isAuthenticated) return;
      // Final progress notification
      server.onProgress?.call(
        filename: fileItem.name,
        bytesTransferred: transferred,
        totalBytes: fileSize,
        speedBytesPerSec: 0,
      );

      server.onTransferComplete?.call();

      // Send 226 ONLY after all data is completely transmitted
      if (isAuthenticated) _send('226 Transfer complete');
      server._log('Successfully transferred ${fileItem.name} ($transferred bytes)');
    } catch (e, stack) {
      server._log('Error during RETR ${fileItem.name}: $e\n$stack');
      try {
        dSocket?.destroy();
      } catch (_) {}
      if (isAuthenticated) _send('426 Transfer aborted: $e');
    } finally {
      await _closePasv();
    }
  }

  Future<void> _closePasv() async {
    final listener = pasvServer;
    final pending = dataSocketCompleter;
    pasvServer = null;
    dataSocketCompleter = null;
    if (pending != null && !pending.isCompleted) pending.complete(null);
    dataSocket?.destroy();
    dataSocket = null;
    await listener?.close();
  }

  Future<void> close() async {
    _cleanup();
    try {
      await socket.close();
      socket.destroy();
    } catch (_) {}
  }

  void _cleanup() {
    _setAuthenticated(false);
    _subscription.cancel();
    _closePasv();
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
  }
}

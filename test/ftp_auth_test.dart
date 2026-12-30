import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:smart_file_transfer/models/qr_payload.dart';
import 'package:smart_file_transfer/services/ftp/ftp_client_service.dart';
import 'package:ftpconnect/ftpconnect.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smart_file_transfer/services/ftp/stream_ftp_server.dart';

void main() {
  late StreamFtpServer server;
  late Socket socket;
  late StreamIterator<String> replies;
  late int port;
  late Directory dir;
  final logs = <String>[];
  final counts = <int>[];

  Future<String> read() async {
    expect(
      await replies.moveNext().timeout(const Duration(seconds: 4)),
      isTrue,
    );
    return replies.current;
  }

  Future<void> command(String line, int expected) async {
    socket.write('$line\r\n');
    expect(await read(), startsWith('$expected '));
  }

  setUp(() async {
    logs.clear();
    counts.clear();
    dir = await Directory.systemTemp.createTemp('pairing');
    final file = await File('${dir.path}/demo.txt').writeAsString('hello');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    port = probe.port;
    await probe.close();
    server = StreamFtpServer(
      port: port,
      localIp: '127.0.0.1',
      username: 'sender1',
      password: 'temporary1',
      files: [FtpTransferFile(name: 'demo.txt', path: file.path, size: 5)],
      onLog: logs.add,
      onClientsChanged: counts.add,
    );
    await server.start();
    addTearDown(() async {
      await server.stop();
      await dir.delete(recursive: true);
    });
    socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    replies = StreamIterator(
      utf8.decoder.bind(socket).transform(const LineSplitter()),
    );
    addTearDown(() async {
      socket.destroy();
      await replies.cancel();
    });
    expect(await read(), startsWith('220 '));
  });

  test('credentials are required in order and must match exactly', () async {
    await command('PASS temporary1', 530);
    await command('USER other', 331);
    await command('PASS temporary1', 530);
    await command('USER sender1', 331);
    await command('PASS incorrect', 530);
    await command('USER sender1', 331);
    await command('PASS temporary1 ', 530);
    await command('SIZE demo.txt', 530);
  });

  test('metadata and file commands require pairing', () async {
    for (final line in [
      'SIZE demo.txt',
      'LIST',
      'NLST',
      'PASV',
      'EPSV',
      'RETR demo.txt',
    ]) {
      await command(line, 530);
    }
  });

  test(
    'new identity revokes file access and the previous data channel',
    () async {
      await command('USER sender1', 331);
      await command('PASS temporary1', 230);
      await command('SIZE demo.txt', 213);
      await command('PASV', 227);
      await command('USER sender1', 331);
      await command('SIZE demo.txt', 530);
      await command('PASS temporary1', 230);
      await command('RETR demo.txt', 425);
      await command('PASS incorrect', 530);
      await command('SIZE demo.txt', 530);
    },
  );

  test('logs exclude credentials on success and failure', () async {
    await command('USER sender1', 331);
    await command('PASS temporary1', 230);
    expect(logs.join(), isNot(contains('temporary1')));
    expect(logs.join(), isNot(contains('sender1')));
    await command('PASS incorrect', 530);
    expect(logs.join(), isNot(contains('incorrect')));
  });

  test('only authenticated peers update sender connection count', () async {
    expect(server.activeClients, 0);
    await command('USER sender1', 331);
    await command('PASS wrong', 530);
    expect(counts, isEmpty);
    await command('USER sender1', 331);
    await command('PASS temporary1', 230);
    expect(server.activeClients, 1);
    await command('QUIT', 221);
    await replies.moveNext().timeout(const Duration(seconds: 4));
    expect(counts, [1, 0]);
    expect(server.activeClients, 0);
  });

  test(
    'receiver explains login rejection without exposing credentials',
    () async {
      final client = FtpClientService();
      final payload = QrPayload.fromMap({
        'host': '127.0.0.1',
        'port': port,
        'user': 'sender1',
        'pass': 'invalid',
        'files': [
          {'name': 'demo.txt', 'size': 5},
        ],
      });
      String? message;
      final success = await client.downloadBatch(
        payload: payload,
        onProgress: (p) {
          if (p.hasError) message = p.errorMessage;
        },
      );
      expect(success, isFalse);
      expect(message, 'Pairing failed. Scan the QR code again.');
      expect(client.lastErrorMessage, message);
    },
  );

  test(
    'receiver keeps network failures distinct from login rejection',
    () async {
      await server.stop();
      final client = FtpClientService();
      final payload = QrPayload.fromMap({
        'host': '127.0.0.1',
        'port': port,
        'files': [
          {'name': 'demo.txt', 'size': 5},
        ],
      });
      expect(
        await client.downloadBatch(payload: payload, onProgress: (_) {}),
        isFalse,
      );
      expect(client.lastErrorMessage, contains('Wi-Fi'));
    },
  );

  test('Android FTPConnect reads the selected file byte for byte', () async {
    final ftp = FTPConnect(
      '127.0.0.1',
      port: port,
      user: 'sender1',
      pass: 'temporary1',
      timeout: 5,
    );
    expect(await ftp.connect(), isTrue);
    try {
      final output = File('${dir.path}/received.txt');
      await ftp.downloadFile('demo.txt', output);
      expect(await output.readAsBytes(), utf8.encode('hello'));
      final next = File('${dir.path}/next.txt');
      await ftp.downloadFile('demo.txt', next);
      expect(await next.readAsBytes(), utf8.encode('hello'));
    } finally {
      await ftp.disconnect();
    }
  });

  for (final action in ['disconnect', 'new login']) {
    test('$action revokes a pending download promptly', () async {
      await command('USER sender1', 331);
      await command('PASS temporary1', 230);
      await command('EPSV', 229);
      await command('RETR demo.txt', 150);
      if (action == 'disconnect') {
        socket.destroy();
      } else {
        await command('USER sender1', 331);
        await command('PASS temporary1', 230);
        await command('RETR demo.txt', 425);
        await command('QUIT', 221);
      }
      for (var i = 0; i < 50 && server.activeClients > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(server.activeClients, 0);
    });
  }
}

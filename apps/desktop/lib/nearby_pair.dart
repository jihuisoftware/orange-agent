import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'owned_model.dart';
import 'src/rust/api/owned_node.dart' show OwnedReview;

/// Discovery is untrusted. Bind one private address and certificate to a tap.
class NearbyNode {
  const NearbyNode._(
    this.ip,
    this.port,
    this.target,
    this.device,
    this.model,
    this.certificate,
    this.mark,
  );
  final String ip, device, model, mark;
  final int port, target;
  final Uint8List certificate;
  String get endpoint => 'https://$ip:$target';

  static NearbyNode parse(Map<Object?, Object?> row) {
    final ip = row['ip'] as String;
    final address = InternetAddress.tryParse(ip);
    if (address == null ||
        address.type != InternetAddressType.IPv4 ||
        address.address != ip) {
      throw const FormatException();
    }
    final bytes = address.rawAddress;
    if (!(bytes[0] == 10 ||
        bytes[0] == 192 && bytes[1] == 168 ||
        bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31)) {
      throw const FormatException();
    }
    int port(String field) {
      final text = row[field] as String;
      final n = int.parse(text);
      if (n.toString() != text || n < 1024 || n > 65535) {
        throw const FormatException();
      }
      return n;
    }

    final device = row['device'] as String;
    final model = row['model'] as String;
    final mark = row['mark'] as String;
    final cert = base64Decode(row['cert'] as String);
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(device) ||
        !RegExp(r'^[A-F0-9]{12}$').hasMatch(mark) ||
        ownedModelLabel(model) == '未识别的模型' ||
        cert.length < 100 ||
        cert.length > 675 ||
        port('port') == port('target')) {
      throw const FormatException();
    }
    return NearbyNode._(
      ip,
      port('port'),
      port('target'),
      device,
      model,
      cert,
      mark,
    );
  }

  bool accepts(OwnedReview r) =>
      r.question == null &&
      r.outputLimit == null &&
      r.device == device &&
      r.endpoint == endpoint &&
      r.modelSha256 == model &&
      r.backend == 'nvidia-llama.cpp';

  static Future<List<NearbyNode>> browse() async {
    final rows = await const MethodChannel('orange_agent/platform')
        .invokeListMethod<Object?>('browseNearbyNodes')
        .timeout(const Duration(seconds: 7));
    final nodes = <NearbyNode>[];
    for (final row in (rows ?? []).take(20)) {
      try {
        nodes.add(parse(row as Map<Object?, Object?>));
      } on Object {
        // One bad advertisement must not hide other nodes.
      }
    }
    return nodes;
  }
}

class NearbyRequest {
  NearbyRequest(this.node) {
    final random = Random.secure();
    nonce = List.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
  final NearbyNode node;
  late final String nonce;
  String get label => '${node.mark}-${nonce.substring(0, 6).toUpperCase()}';
  SecureSocket? _socket;
  bool _closed = false, _started = false;

  void cancel() {
    _closed = true;
    _socket?.destroy();
  }

  Future<String?> receive() async {
    if (_started || _closed) throw StateError('Pair request expired');
    _started = true;
    final context = SecurityContext(withTrustedRoots: false);
    // This one-session listener has no public CA. Trust only the exact DER
    // advertised for this tap, during its validity window. The same certificate
    // fingerprint is shown at both ends. Verify again before writing any bytes.
    bool pinned(X509Certificate cert) {
      final now = DateTime.now();
      return !now.isBefore(cert.startValidity) &&
          now.isBefore(cert.endValidity) &&
          listEquals(cert.der, node.certificate);
    }

    final socket = await SecureSocket.connect(
      node.ip,
      node.port,
      context: context,
      onBadCertificate: pinned,
      timeout: const Duration(seconds: 5),
    );
    _socket = socket;
    try {
      final cert = socket.peerCertificate;
      if (_closed || cert == null || !pinned(cert)) {
        throw const FormatException();
      }
      socket.write('ORANGE-PAIR/1 $nonce\n');
      await socket.flush();
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in socket.timeout(const Duration(seconds: 52))) {
        if (bytes.length + chunk.length > 20001) throw const FormatException();
        bytes.add(chunk);
        if (chunk.contains(10)) break;
      }
      final line = ascii.decode(bytes.takeBytes());
      if (_closed || !line.endsWith('\n')) throw const FormatException();
      if (line == 'DENIED\n') return null;
      return line.trimRight();
    } finally {
      cancel();
    }
  }
}

// The client is real. The test service only accepts one synthetic creation
// and read-only status checks, with no merchant session or payment endpoint.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/personal_checkout.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void verify(bool ok, String why) {
  if (!ok) throw StateError(why);
}

Future<void> denied(Future<dynamic> action, String reason) async {
  try {
    await action;
  } on BridgeError catch (e) {
    verify(e.code == reason, 'unexpected error: $reason -> ${e.code}');
    return;
  }
  throw StateError('expected $reason');
}

Future<void> main(List<String> args) async {
  final root = Directory(args.first).resolveSymbolicLinksSync();
  verify(
    RegExp(r'^/private/tmp/oa-checkout-[a-zA-Z0-9_-]+$').hasMatch(root) &&
        Platform.environment['ORANGE_USD_SANDBOX'] == '1',
    'temporary profile only',
  );
  final cert = SecurityContext()
    ..useCertificateChain('$root/tls/cert.pem')
    ..usePrivateKey('$root/tls/key.pem');
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    43122,
    cert,
  );
  await RustLib.init(externalLibrary: ExternalLibrary.open(args[1]));
  final h = (await openPersonalProfile('$root/client')).handle;
  try {
    final login = await beginCheckoutLogin(
      handle: h,
      localCertificatePem: File('$root/tls/ca.pem').readAsStringSync(),
    );
    final ref = login.pairingHandle;
    const offer = {
      'offer_id': 'temporary',
      'currency': 'usd',
      'amount_minor': '500',
      'microcredits': '5000000',
    };
    const base = '/api/v1/automation/test-checkout';
    var posts = 0, reads = 0, catalogs = 0, unexpected = 0;
    String? id;
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final res = req.response;
      final path = req.uri.path;
      res.headers.contentType = ContentType.json;
      res.headers.set('x-orange-ledger', 'usd-micro-v1');
      Object? data;
      if (req.method == 'POST' && path == '$base-pairing') {
        data = {
          'grant_id': login.pairingId,
          'scope': 'checkout:test',
          'expires_unix': (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 300)
              .toString(),
        };
      } else if (req.method == 'DELETE' && path == '$base-pairing') {
        res.statusCode = 204;
      } else if (req.method == 'GET' && path == '$base/catalog') {
        catalogs++;
        data = {
          'test_mode': true,
          'merchant_id': 'acct_fixture',
          'owner_id': 'personal',
          'user_id': 'alice',
          'spending_paused': false,
          'restricted_orders': [],
          'offers': [offer],
          'orders': [],
          'next_cursor': null,
        };
      } else if (req.method == 'POST' &&
          path == '$base/orders' &&
          posts++ == 0) {
        final intent = jsonDecode(body) as Map;
        id = intent['order_id'] as String;
        verify(
          id == req.headers.value('idempotency-key') &&
              intent['action'] == 'create',
          'wrong order',
        );
        // The original order exists. Lose the HTTP response before its headers.
        final socket = await res.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      } else if (req.method == 'GET' &&
          id != null &&
          path == '$base/orders/$id' &&
          body.isEmpty &&
          !req.uri.hasQuery) {
        if (++reads == 1) {
          res.statusCode = 404;
        } else {
          data = {
            'order_id': id,
            'owner_id': 'personal',
            'state': 'created',
            'offer': offer,
          };
        }
      } else {
        unexpected++;
        res.statusCode = 409;
      }
      if (data != null) res.write(jsonEncode(data));
      await res.close();
    });
    await confirmCheckoutLogin(handle: h, pairingHandle: ref, proof: 'a' * 32);
    Future<CheckoutPage> load() =>
        readCheckoutStatusCatalog(handle: h, pairingHandle: ref);
    final page = await load();
    Future<CheckoutRecord> create() => createTestCheckout(
      handle: h,
      pairingHandle: ref,
      confirmation: page.confirmation,
      offer: page.offers.single,
    );
    Future<CheckoutRecord> recover() =>
        readUnconfirmedTestCheckout(handle: h, pairingHandle: ref);
    const pending = 'CHECKOUT_CREATION_PENDING';
    await denied(create(), pending);
    await denied(load(), pending);
    await denied(recover(), pending);
    await denied(create(), pending);
    final saved = await recover();
    verify(
      saved.orderId == id &&
          saved.state == 'created' &&
          saved.offer == page.offers.single,
      'unmatched read',
    );
    await denied(recover(), 'CHECKOUT_SESSION_CHANGED');
    await disconnectCheckoutLogin(handle: h, pairingHandle: ref);
    verify(
      posts == 1 && reads == 2 && catalogs == 1 && unexpected == 0,
      'unexpected network action',
    );
    stdout.writeln(
      'CHECKOUT create=1 lost_reply=true get=2 first=404 recovered=true repeated=0 merchant=0',
    );
  } finally {
    await server.close(force: true);
    await closeHost(handle: h);
    RustLib.dispose();
  }
}

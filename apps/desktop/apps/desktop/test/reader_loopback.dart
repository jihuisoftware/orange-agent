// Run with 'dart test/reader_loopback.dart' and OpenSSL 3 on the PATH.
// Local transport only. No change to production trust or host resolution.
import 'dart:convert';
import 'dart:io';

import 'package:orange_desktop/research/reader.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
}

Future<void> main() async {
  final dir = await Directory.systemTemp.createTemp('orange-reader-');
  final cert = '${dir.path}/test.pem';
  final key = '${dir.path}/test.key';
  HttpServer? server;
  final client = ResearchClient();
  try {
    Future<void> issue(String command) async {
      final build = await Process.run(
        'openssl',
        command.split(' '),
        workingDirectory: dir.path,
      );
      check(build.exitCode == 0, 'ephemeral TLS fixture needs OpenSSL 3');
    }

    await issue(
      'req -newkey rsa:2048 -x509 -nodes -days 1 -subj /CN=ReaderFixtureCA -keyout ca.key -out ca.pem -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign',
    );
    await issue(
      'req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout test.key -out test.csr',
    );
    await File('${dir.path}/leaf.cnf').writeAsString(
      'basicConstraints=critical,CA:FALSE\n'
      'keyUsage=critical,digitalSignature,keyEncipherment\n'
      'extendedKeyUsage=serverAuth\n'
      'subjectAltName=IP:127.0.0.1,DNS:localhost\n',
    );
    await issue(
      'x509 -req -in test.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out test.pem -days 1 -sha256 -extfile leaf.cnf',
    );
    final tls = SecurityContext()
      ..useCertificateChain(cert)
      ..usePrivateKey(key);
    final trust = SecurityContext()
      ..setTrustedCertificates('${dir.path}/ca.pem');
    final addr = InternetAddress.loopbackIPv4;
    final site = server = await HttpServer.bindSecure(addr, 0, tls);
    final requests = <String>[];
    final root = Uri.parse('https://developer.mozilla.org/en-US/docs/');
    site.listen((req) async {
      check(
        req.method == 'GET' &&
            req.requestedUri.host == root.host &&
            req.headers.value('authorization') == null &&
            req.headers.value('referer') == null &&
            req.cookies.isEmpty,
        'unexpected request or ambient state',
      );
      requests.add(req.uri.path);
      final out = req.response;
      out.cookies.add(Cookie('ignored', 'abc'));
      final file = req.uri.pathSegments.last;
      out.headers.contentType = ContentType.text;
      switch (file) {
        case 'index.html':
          out.headers.contentType = ContentType.html;
          out.write(
            '<form action="/en-US/search"><input name="q"></form><main><p>Guide</p><a href="data.csv">Data</a></main>',
          );
        case 'search':
          check(
            req.uri.queryParametersAll.length == 1 &&
                req.uri.queryParametersAll['q']!.single == 'A & B',
            'exact approved query',
          );
          out.headers.contentType = ContentType.html;
          out.write('<main><a href="/en-US/docs/Example">Click</a></main>');
        case 'data.csv':
          out.headers.contentType = ContentType(
            'text',
            'csv',
            charset: 'utf-8',
          );
          out.headers.set(
            'content-disposition',
            'attachment; filename="unsafe.command"',
          );
          out.add(utf8.encode('橙,12\r\n'));
        case 'redirect.txt':
          out.statusCode = 302;
          out.headers.set('location', '/en-US/docs/replayed.txt');
        case 'bad.txt':
          out.headers.contentType = ContentType.html;
          out.write('<script>no()</script>');
        case 'encoding.txt':
          out.headers.contentType = ContentType(
            'text',
            'plain',
            charset: 'iso-8859-1',
          );
          out.write('no');
        case 'oversize.txt':
          out.headers.chunkedTransferEncoding = true;
          out.add(List.filled(32768, 65));
          out.add(List.filled(32769, 66));
        default:
          throw StateError('unapproved URL');
      }
      await out.close();
    });
    Future<T> local<T>(Future<T> Function() run) async {
      final http = HttpClient()
        ..connectionFactory = (uri, proxy, port) {
          check(
            uri.host == root.host && uri.scheme == 'https' && proxy == null,
            'origin/proxy',
          );
          return SecureSocket.startConnect(addr, site.port, context: trust);
        };
      return HttpOverrides.runZoned(run, createHttpClient: (_) => http);
    }

    final page = await local(() => client.open(root.resolve('index.html')));
    final hits = await local(
      () => client.submitSearch(page.searchForm!.prepare('A & B')),
    );
    check(hits.single.url == root.resolve('Example'), 'filtered search result');
    final file = await local(() => client.download(page.downloads.single.url));
    check(
      file.text == '橙,12\r\n' && file.url == root.resolve('data.csv'),
      'raw bytes or name',
    );
    for (final name in ['redirect', 'bad', 'encoding', 'oversize']) {
      try {
        await local(() => client.download(root.resolve('$name.txt')));
        throw StateError('accepted $name');
      } on FormatException {
        // No automatic follow or retry.
      }
    }
    check(
      requests.length == 7 && requests.toSet().length == 7,
      'duplicate or missing request',
    );
    stdout.writeln(
      'PASS local TLS only · 7 GET · 1 form · 1 CSV · 4 denied · no cookies, redirects or retries',
    );
  } finally {
    client.cancel();
    await server?.close(force: true);
    await dir.delete(recursive: true);
  }
}

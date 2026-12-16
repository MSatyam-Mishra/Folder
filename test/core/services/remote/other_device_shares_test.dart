import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:folders/core/services/file_server/ftp_file_server.dart';
import 'package:folders/core/services/file_server/http_file_server.dart';
import 'package:folders/core/services/remote/ftp/ftp_fs.dart';
import 'package:folders/core/services/remote/http/http_share_fs.dart';
import 'package:folders/core/services/remote/known_hosts.dart';
import 'package:folders/core/services/remote/remote_fs.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

class _FakeResources implements FileServerResources {
  @override
  String get folderIcon => 'folder';

  @override
  String iconFor(String name, {required bool dark}) => 'file';

  @override
  Future<String?> iconSvg(String id) async => '<svg/>';

  @override
  Future<Uint8List?> font() async => null;

  @override
  Future<Uint8List?> thumbnail(File file, int size) async => null;
}

/// A web server with folder pages as Apache, nginx, Python and IIS write
/// them, and the files they link to.
class _Site {
  late HttpServer _server;

  /// Folder pages by decoded path, ending in `/`.
  final pages = <String, String>{};
  final files = <String, List<int>>{};
  final modified = DateTime.utc(2026, 11, 2, 9, 30);

  /// Whether it honours Range, and answers HEAD.
  bool ranges = true;
  bool heads = true;

  /// `user:password` for Basic sign-in, when it asks for one.
  String? login;

  int get port => _server.port;

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> stop() => _server.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final login = this.login;
    if (login != null &&
        request.headers.value(HttpHeaders.authorizationHeader) != 'Basic ${base64.encode(utf8.encode(login))}') {
      response
        ..statusCode = 401
        ..headers.set(HttpHeaders.wwwAuthenticateHeader, 'Basic realm="files"');
      await response.close();
      return;
    }
    final path = Uri.decodeFull(request.uri.path);
    final page = pages[path];
    if (page != null) {
      response.headers.contentType = ContentType.html;
      response.write(page);
    } else if (!path.endsWith('/') && pages.containsKey('$path/')) {
      response
        ..statusCode = 301
        ..headers.set(HttpHeaders.locationHeader, '${request.uri.path}/');
    } else if (files[path] case final bytes?) {
      if (request.method == 'HEAD' && !heads) {
        response.statusCode = 405;
      } else {
        var (start, end) = (0, bytes.length);
        final range = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
        if (ranges && range != null) {
          start = int.parse(range[1]!);
          if (range[2]!.isNotEmpty) end = int.parse(range[2]!) + 1;
          response
            ..statusCode = 206
            ..headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-${end - 1}/${bytes.length}');
        }
        response.headers
          ..contentType = ContentType.binary
          ..contentLength = end - start
          ..set(HttpHeaders.lastModifiedHeader, HttpDate.format(modified));
        if (request.method != 'HEAD') response.add(bytes.sublist(start, end));
      }
    } else {
      response.statusCode = 404;
    }
    await response.close();
  }
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    RemoteKnownHosts.instance.reset();
  });

  Future<String> readAll(Stream<List<int>> stream) async =>
      utf8.decode([for (final chunk in await stream.toList()) ...chunk]);

  Matcher fails(RemoteErrorKind kind, [Object? message]) => throwsA(isA<RemoteException>()
      .having((e) => e.kind, 'kind', kind)
      .having((e) => e.message, 'message', message ?? anything));

  RemoteConnection place(String host, {String root = '/', String user = '', int? port}) =>
      RemoteConnection(id: 'web', protocol: RemoteProtocol.http, name: 'Web', host: host, port: port, rootPath: root, username: user);

  group("Web share: another device's Wi-Fi sharing", () {
    late Directory temp;
    late HttpFileServer server;
    late HttpShareFileSystem fs;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('web_share_test');
      await File(p.join(temp.path, 'hello.txt')).writeAsString('hello world');
      await File(p.join(temp.path, "R&D 'notes' #1.txt")).writeAsString('x');
      await File(p.join(temp.path, 'index.html')).writeAsString('<a href="trap.txt">not a listing</a>');
      await File(p.join(temp.path, '.hidden')).writeAsString('h');
      final sub = await Directory(p.join(temp.path, 'Sub folder')).create();
      await File(p.join(sub.path, 'ünïcode #1.md')).writeAsString('# hi');
      await Directory(p.join(sub.path, 'empty')).create();
      server = HttpFileServer(resources: _FakeResources());
      await server.start(temp.path, theme: WebTheme.fallback, port: 0);
      fs = HttpShareFileSystem(place('127.0.0.1:${Uri.parse(server.url!).port}'), MemoryRemoteSecrets());
      await fs.connect();
    });

    tearDown(() async {
      await fs.close();
      await server.stop();
      await temp.delete(recursive: true);
    });

    test('lists its folders with exact names, sizes and dates', () async {
      final root = {for (final e in await fs.list('/')) e.name: e};
      expect(root.keys, unorderedEquals(['hello.txt', "R&D 'notes' #1.txt", 'index.html', '.hidden', 'Sub folder']));
      expect(root['Sub folder']!.isDirectory, isTrue);
      expect(root['hello.txt']!.path, '/hello.txt');
      expect(root['hello.txt']!.size, 11);
      final onDisk = File(p.join(temp.path, 'hello.txt')).lastModifiedSync();
      expect(root['hello.txt']!.modified!.millisecondsSinceEpoch, onDisk.millisecondsSinceEpoch);

      final sub = {for (final e in await fs.list('/Sub folder')) e.name: e};
      expect(sub.keys, unorderedEquals(['ünïcode #1.md', 'empty']));
      expect(sub['ünïcode #1.md']!.path, '/Sub folder/ünïcode #1.md');
      expect(sub['empty']!.isDirectory, isTrue);
      expect(await fs.list('/Sub folder/empty'), isEmpty);
    });

    test('stat, and reads whole or a part', () async {
      expect((await fs.stat('/hello.txt')).size, 11);
      expect((await fs.stat('/Sub folder')).isDirectory, isTrue);
      expect((await fs.stat('/')).isDirectory, isTrue);
      await expectLater(fs.stat('/nothing.txt'), fails(RemoteErrorKind.notFound));
      expect(await readAll(fs.openRead('/hello.txt')), 'hello world');
      expect(await readAll(fs.openRead('/hello.txt', start: 6)), 'world');
      expect(await readAll(fs.openRead('/hello.txt', start: 2, end: 5)), 'llo');
      expect(await readAll(fs.openRead('/Sub folder/ünïcode #1.md')), '# hi');
    });

    test('the address typed whole, with a folder in it', () async {
      final port = Uri.parse(server.url!).port;
      final whole = HttpShareFileSystem(place('http://127.0.0.1:$port/Sub%20folder/'), MemoryRemoteSecrets());
      await whole.connect();
      expect([for (final e in await whole.list('/')) e.name], unorderedEquals(['ünïcode #1.md', 'empty']));
      await whole.close();
      final rooted = HttpShareFileSystem(place('127.0.0.1', port: port, root: '/Sub folder'), MemoryRemoteSecrets());
      await rooted.connect();
      expect([for (final e in await rooted.list('/Sub folder')) e.name], contains('empty'));
      await rooted.close();
    });

    test('takes no files unless the other device allows uploads', () async {
      await expectLater(fs.write('/new.txt', Stream.value(utf8.encode('new')), length: 3),
          fails(RemoteErrorKind.permission, contains('Allow uploads')));
      await expectLater(fs.createDirectory('/New'), fails(RemoteErrorKind.permission));
      expect(File(p.join(temp.path, 'new.txt')).existsSync(), isFalse);
    });

    test('with uploads allowed: new files go in, nothing is replaced or removed', () async {
      server.allowUploads = true;
      var sent = 0;
      await fs.write('/Sub folder/new #2.txt', Stream.fromIterable([utf8.encode('new '), utf8.encode('file')]),
          length: 8, onProgress: (s) => sent = s);
      expect(sent, 8);
      expect(File(p.join(temp.path, 'Sub folder', 'new #2.txt')).readAsStringSync(), 'new file');
      expect([for (final e in await fs.list('/Sub folder')) e.name], contains('new #2.txt'));
      // Unknown length: sent in chunks.
      await fs.write('/streamed.txt', Stream.value(utf8.encode('chunked')));
      expect(File(p.join(temp.path, 'streamed.txt')).readAsStringSync(), 'chunked');

      await expectLater(fs.write('/hello.txt', Stream.value([1]), length: 1), fails(RemoteErrorKind.alreadyExists));
      await expectLater(
          fs.write('/hello.txt', Stream.value([1]), length: 1, overwrite: true), fails(RemoteErrorKind.unsupported));
      expect(File(p.join(temp.path, 'hello.txt')).readAsStringSync(), 'hello world');
      await expectLater(fs.createDirectory('/New'), fails(RemoteErrorKind.permission, contains('only takes new files')));
      await expectLater(fs.delete('/hello.txt'), fails(RemoteErrorKind.permission));
      await expectLater(fs.rename('/hello.txt', '/bye.txt'), fails(RemoteErrorKind.permission));
    });

    test('sharing only some items: only those show', () async {
      await server.start(temp.path, theme: WebTheme.fallback, port: 0, only: [p.join(temp.path, 'hello.txt')]);
      final some = HttpShareFileSystem(place('127.0.0.1:${Uri.parse(server.url!).port}'), MemoryRemoteSecrets());
      await some.connect();
      expect([for (final e in await some.list('/')) e.name], ['hello.txt']);
      await some.close();
    });
  });

  group('Web share: other web servers', () {
    late _Site site;

    setUp(() async {
      site = _Site()
        ..files['/pub/notes #1.txt'] = utf8.encode('n' * 12000)
        ..files['/pub/café.mp4'] = List.generate(300, (i) => i % 256)
        ..files['/nginx/a.bin'] = List.filled(300, 1)
        ..files['/py/single.txt'] = utf8.encode('single')
        ..files['/py/.hidden'] = utf8.encode('h')
        ..files['/iis/files/report.pdf'] = List.filled(42, 2)
        ..files['/file.txt'] = utf8.encode('just a file');
      site.pages
        // Apache: a table, sort links, a link up, its own address.
        ..['/pub/'] = '<html><head><title>Index of /pub</title></head><body><h1>Index of /pub</h1>'
            '<table><tr><th><a href="?C=N;O=D">Name</a></th><th><a href="?C=M;O=A">Last modified</a></th>'
            '<th><a href="?C=S;O=A">Size</a></th></tr>'
            '<tr><td><a href="/">Parent Directory</a></td><td>&nbsp;</td><td align="right">  - </td></tr>'
            '<tr><td><a href="Photos%20%26%20Clips/">Photos &amp; Clips/</a></td><td align="right">2026-11-02 09:30</td><td>-</td></tr>'
            '<tr><td><a href="notes%20%231.txt">notes #1.txt</a></td><td align="right">2026-11-02 09:30</td><td align="right"> 12K</td></tr>'
            '<tr><td><a href="caf%C3%A9.mp4">café.mp4</a></td><td align="right">2026-11-02 09:30</td><td align="right">300</td></tr>'
            '</table><address>Apache Server at <a href="http://example.org/">example.org</a></address></body></html>'
        ..['/pub/Photos & Clips/'] = '<html><body><a href="../">Up</a></body></html>'
        // nginx: preformatted, with ../
        ..['/nginx/'] = '<html><head><title>Index of /nginx/</title></head><body><h1>Index of /nginx/</h1><hr><pre>'
            '<a href="../">../</a>\n<a href="docs/">docs/</a>      02-Nov-2026 09:30       -\n'
            '<a href="a.bin">a.bin</a>      02-Nov-2026 09:30     300\n</pre><hr></body></html>'
        ..['/nginx/docs/'] = '<html><body><pre><a href="../">../</a></pre></body></html>'
        // Python's http.server: a list, single quotes, a folder linked without its slash.
        ..['/py/'] = "<ul><li><a href='.hidden'>.hidden</a></li><li><a href=sub/>sub/</a></li>"
            "<li><a href='single.txt'>single.txt</a></li><li><a href='noslash'>noslash</a></li></ul>"
        ..['/py/sub/'] = '<ul></ul>'
        ..['/py/noslash/'] = '<ul></ul>'
        // IIS: addresses from the server's root, in capitals.
        ..['/iis/files/'] = '<pre><A HREF="/iis/">[To Parent Directory]</A><br><br>'
            ' Monday, November 2, 2026  9:30 AM        &lt;dir&gt; <A HREF="/iis/files/Old%20Stuff/">Old Stuff</A><br>'
            ' Monday, November 2, 2026  9:30 AM           42 <A HREF="/iis/files/report.pdf">report.pdf</A><br></pre>';
      await site.start();
    });

    tearDown(() => site.stop());

    Future<Map<String, RemoteEntry>> listed(String host, String path) async {
      final fs = HttpShareFileSystem(place(host), MemoryRemoteSecrets());
      await fs.connect();
      final entries = {for (final e in await fs.list(path)) e.name: e};
      await fs.close();
      return entries;
    }

    test("Apache's page: its files and folders, not its sort links, the way up or other sites", () async {
      final entries = await listed('127.0.0.1:${site.port}/pub', '/');
      expect(entries.keys, unorderedEquals(['Photos & Clips', 'notes #1.txt', 'café.mp4']));
      expect(entries['Photos & Clips']!.isDirectory, isTrue);
      // Exact, not the page's "12K", and the server's date.
      expect(entries['notes #1.txt']!.size, 12000);
      expect(entries['notes #1.txt']!.modified, site.modified.toLocal());
      expect(entries['café.mp4']!.size, 300);
    });

    test("nginx's, Python's and IIS's pages", () async {
      final nginx = await listed('127.0.0.1:${site.port}/nginx', '/');
      expect(nginx.keys, unorderedEquals(['docs', 'a.bin']));
      expect(nginx['docs']!.isDirectory, isTrue);
      expect(nginx['a.bin']!.size, 300);

      final python = await listed('127.0.0.1:${site.port}/py', '/');
      expect(python.keys, unorderedEquals(['.hidden', 'sub', 'single.txt', 'noslash']));
      expect(python['sub']!.isDirectory, isTrue);
      expect(python['noslash']!.isDirectory, isTrue, reason: 'the server adds its slash');
      expect(python['single.txt']!.size, 6);

      final iis = await listed('127.0.0.1:${site.port}/iis/files', '/');
      expect(iis.keys, unorderedEquals(['Old Stuff', 'report.pdf']));
      expect(iis['Old Stuff']!.isDirectory, isTrue);
      expect(iis['report.pdf']!.size, 42);
    });

    test('browsing down, stat and reading, also from a server that ignores Range', () async {
      final fs = HttpShareFileSystem(place('http://127.0.0.1:${site.port}/pub/'), MemoryRemoteSecrets());
      await fs.connect();
      expect(await fs.list('/Photos & Clips'), isEmpty);
      expect((await fs.stat('/Photos & Clips')).isDirectory, isTrue);
      final video = await fs.stat('/café.mp4');
      expect((video.size, video.isDirectory), (300, false));
      await expectLater(fs.stat('/gone.txt'), fails(RemoteErrorKind.notFound));
      Future<List<int>> bytes(int start, int? end) async =>
          [for (final chunk in await fs.openRead('/café.mp4', start: start, end: end).toList()) ...chunk];
      expect(await bytes(10, 20), List.generate(10, (i) => 10 + i));
      site.ranges = false;
      expect(await bytes(250, 260), List.generate(10, (i) => (250 + i) % 256));
      expect((await bytes(0, null)).length, 300);
      await fs.close();
    });

    test('read-only: nothing can be added, made, renamed or deleted', () async {
      final fs = HttpShareFileSystem(place('127.0.0.1:${site.port}/pub'), MemoryRemoteSecrets());
      await fs.connect();
      await expectLater(fs.write('/new.txt', Stream.value([1]), length: 1),
          fails(RemoteErrorKind.permission, 'This web share can only be read.'));
      await expectLater(fs.createDirectory('/New'), fails(RemoteErrorKind.permission));
      await expectLater(fs.delete('/café.mp4'), fails(RemoteErrorKind.permission));
      await expectLater(fs.rename('/café.mp4', '/x.mp4'), fails(RemoteErrorKind.permission));
      await fs.close();
    });

    test('a server that asks to sign in', () async {
      site.login = 'me:secret';
      final host = '127.0.0.1:${site.port}/pub';
      await expectLater(HttpShareFileSystem(place(host), MemoryRemoteSecrets()).connect(), fails(RemoteErrorKind.auth));
      await expectLater(
        HttpShareFileSystem(place(host, user: 'me'), MemoryRemoteSecrets({'password': 'wrong'})).connect(),
        fails(RemoteErrorKind.auth),
      );
      final fs = HttpShareFileSystem(place(host, user: 'me'), MemoryRemoteSecrets({'password': 'secret'}));
      await fs.connect();
      expect((await fs.list('/')).length, 3);
      expect((await fs.stat('/notes #1.txt')).size, 12000);
      await fs.close();
    });

    test('an address with no list of files, or none at all, says so', () async {
      await expectLater(
        HttpShareFileSystem(place('127.0.0.1:${site.port}/file.txt'), MemoryRemoteSecrets()).connect(),
        fails(RemoteErrorKind.notFound, contains('a file, not a list of files')),
      );
      await expectLater(
        HttpShareFileSystem(place('127.0.0.1:${site.port}/missing'), MemoryRemoteSecrets()).connect(),
        fails(RemoteErrorKind.notFound),
      );
      await expectLater(HttpShareFileSystem(place('ftp://somewhere'), MemoryRemoteSecrets()).connect(),
          fails(RemoteErrorKind.other, contains("isn't a web address")));
      // Nothing listens there.
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      await expectLater(
          HttpShareFileSystem(place('127.0.0.1:$port'), MemoryRemoteSecrets()).connect(), fails(RemoteErrorKind.network));
    });

    test('a server without HEAD still lists, sizes come when it can tell', () async {
      site.heads = false;
      final entries = await listed('127.0.0.1:${site.port}/nginx', '/');
      expect(entries.keys, unorderedEquals(['docs', 'a.bin']));
      expect(entries['a.bin']!.isDirectory, isFalse);
    });
  });

  group('Web share: reading pages', () {
    test('the address typed in its forms', () {
      Uri? base(String host, {int? port, bool https = false}) => HttpShareFileSystem.baseOf(RemoteConnection(
            id: 'x',
            protocol: RemoteProtocol.http,
            name: 'x',
            host: host,
            port: port,
            options: {'https': '$https'},
          ));
      expect(base('192.168.1.20:8080').toString(), 'http://192.168.1.20:8080');
      expect(base('http://192.168.1.20:8080/').toString(), 'http://192.168.1.20:8080');
      expect(base('192.168.1.20', port: 9000).toString(), 'http://192.168.1.20:9000');
      expect(base('nas.local/Shared%20Files/', https: true).toString(), 'https://nas.local/Shared%20Files');
      expect(base('https://files.example.org/pub').toString(), 'https://files.example.org/pub');
      expect(base(''), isNull);
      expect(base('ftp://192.168.1.20'), isNull);
    });

    test("HTML's character references", () {
      expect(HttpShareFileSystem.unescapeHtml('R&amp;D &#39;a&#x27; &lt;1&gt; &quot;q&quot; &#x1F600; &bogus; &#0;'),
          'R&D \'a\' <1> "q" 😀 &bogus; &#0;');
    });

    test('links: only the folder\'s children', () {
      final links = HttpShareFileSystem.linkedChildren(
        '<a href="a.txt">a</a> <a href="./b/">b</a> <a href="../up.txt">up</a> <a href="/root.txt">root</a> '
        '<a href="sub/deeper.txt">deep</a> <a href="#top">top</a> <a href="a.txt">again</a> '
        '<a href="https://other.example/x.txt">x</a> <a href="c.txt?download">c</a> <a href="">self</a> '
        '<a class="x" HREF = "d%20e.txt">d</a>',
        Uri.parse('http://host:81/files/'),
      );
      expect(links, [(name: 'a.txt', isDirectory: false), (name: 'b', isDirectory: true), (name: 'd e.txt', isDirectory: false)]);
    });
  });

  group("FTP: another device's Wi-Fi sharing", () {
    late Directory temp;
    late FtpFileServer server;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('ftp_share_test');
      await File(p.join(temp.path, 'hello.txt')).writeAsString('hello world');
      await Directory(p.join(temp.path, 'Photos')).create();
      server = FtpFileServer();
    });

    tearDown(() async {
      await server.stop();
      await temp.delete(recursive: true);
    });

    FtpFileSystem client({String password = 'abc234'}) => FtpFileSystem(
          RemoteConnection(
            id: 'ftp',
            protocol: RemoteProtocol.ftp,
            name: 'Phone',
            host: '127.0.0.1',
            port: server.port,
            username: 'explorer',
          ),
          MemoryRemoteSecrets({'password': password}),
        );

    test('browsed and read with its user name and password; a wrong one is refused', () async {
      await server.start(temp.path, username: 'explorer', password: 'abc234', port: 0);
      await expectLater(client(password: 'nope').connect(), fails(RemoteErrorKind.auth));
      final fs = client();
      await fs.connect();
      final root = {for (final e in await fs.list('/')) e.name: e};
      expect(root.keys, unorderedEquals(['hello.txt', 'Photos']));
      expect(root['hello.txt']!.size, 11);
      expect(root['Photos']!.isDirectory, isTrue);
      expect(await readAll(fs.openRead('/hello.txt', start: 6)), 'world');
      await expectLater(fs.write('/new.txt', Stream.value([1]), length: 1), throwsA(isA<RemoteException>()));
      expect(File(p.join(temp.path, 'new.txt')).existsSync(), isFalse);
      await fs.close();
    });

    test('with changes allowed: add, make, rename and delete', () async {
      await server.start(temp.path, username: 'explorer', password: 'abc234', allowChanges: true, port: 0);
      final fs = client();
      await fs.connect();
      await fs.write('/Photos/new.txt', Stream.value(utf8.encode('new')), length: 3);
      expect(File(p.join(temp.path, 'Photos', 'new.txt')).readAsStringSync(), 'new');
      await fs.createDirectory('/Made');
      await fs.rename('/hello.txt', '/Made/hi.txt');
      expect(File(p.join(temp.path, 'Made', 'hi.txt')).readAsStringSync(), 'hello world');
      await fs.delete('/Photos/new.txt');
      expect(File(p.join(temp.path, 'Photos', 'new.txt')).existsSync(), isFalse);
      await fs.close();
    });
  });
}

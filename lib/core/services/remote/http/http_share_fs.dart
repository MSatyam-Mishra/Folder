import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:folders/core/services/remote/known_hosts.dart';
import 'package:folders/core/services/remote/remote_fs.dart';
import 'package:folders/core/services/remote/remote_pool.dart' show remoteError;
import 'package:folders/core/services/remote/webdav/http_auth.dart';
import 'package:shadcn_ui/shadcn_ui.dart' show LucideIcons;

/// "Web share" in "Add a place": what another device shares in the browser
/// (Folders' Wi-Fi sharing), or any web server that lists its folders.
final httpShareProtocol = RemoteProtocolInfo(
  protocol: RemoteProtocol.http,
  label: 'Web share (HTTP)',
  description: "Another device's Wi-Fi sharing, or a web server's file list",
  icon: LucideIcons.link,
  hostHint: '192.168.1.20:8080, or the whole address',
  options: const [
    RemoteOptionField(
      key: 'https',
      label: 'Secure connection (HTTPS)',
      defaultValue: 'false',
    ),
  ],
  create: (connection, secrets) => HttpShareFileSystem(connection, secrets),
);

const _readOnly = 'This web share can only be read.';
const _noUploads = 'This share doesn\'t take files. On the other device, turn on "Allow uploads".';
const _onlyNewFiles = 'A web share only takes new files: nothing there can be made, renamed or deleted.';

/// What the server answered: the status, its headers and, unless streamed,
/// the body.
class _Answer {
  _Answer(this.response, this.body);

  final HttpClientResponse response;
  final String body;

  int get status => response.statusCode;
}

/// [RemoteFileSystem] over the pages a web server shows for its folders.
///
/// Folders' own share marks each item on its page with its name, size and
/// date, which are read as they are; it takes new files when the other
/// device allows uploads. Any other server's page (Apache, nginx, IIS,
/// Python's http.server...) is read for the links to what's in the folder,
/// and each file's size and date are asked of the server (HEAD), as pages
/// round sizes or leave them out. Those servers are read-only. Reads use
/// Range, so videos seek. Basic and Digest sign-in; a certificate this
/// device doesn't trust can be trusted on first use.
class HttpShareFileSystem implements RemoteFileSystem {
  HttpShareFileSystem(this.connection, this.secrets, {RemoteKnownHosts? knownHosts})
      : knownHosts = knownHosts ?? RemoteKnownHosts.instance,
        _base = baseOf(connection);

  @override
  final RemoteConnection connection;
  final RemoteSecrets secrets;
  final RemoteKnownHosts knownHosts;

  /// The address of the place's root; null if the host isn't an address.
  final Uri? _base;
  HttpClient? _client;
  HttpAuthenticator? _auth;
  TlsTrust? _trust;

  /// Whether the server is Folders' share (null until a folder was listed),
  /// and whether it takes files.
  bool? _folders;
  bool _uploads = false;

  /// Folders listed lately, for [stat]: a file's details are on its folder's
  /// page.
  final _listed = <String, (DateTime, List<RemoteEntry>)>{};
  static const _fresh = Duration(seconds: 10);

  /// At most this many files a folder are asked about (HEAD) when listed;
  /// past it their sizes come when they're opened.
  static const _askLimit = 400;

  /// The address of [connection]'s root: the host typed with or without
  /// `http://`, a port and a path (`192.168.1.20:8080/Photos`).
  @visibleForTesting
  static Uri? baseOf(RemoteConnection connection) {
    final host = connection.host.trim();
    if (host.isEmpty) return null;
    final https = connection.options['https'] == 'true';
    final Uri whole;
    try {
      whole = Uri.parse(host.contains('://') ? host : '${https ? 'https' : 'http'}://$host');
    } on FormatException {
      return null;
    }
    if (whole.host.isEmpty || (whole.scheme != 'http' && whole.scheme != 'https')) return null;
    final path = RemotePaths.normalize(whole.path);
    return Uri(
      scheme: whole.scheme,
      host: whole.host,
      port: connection.port ?? (whole.hasPort ? whole.port : null),
      path: path == '/' ? '' : path,
    );
  }

  /// The address of [path], with a slash at the end for a folder.
  Uri _uri(String path, {bool folder = false}) {
    final base = _base!;
    final tail = RemotePaths.normalize(path).split('/').where((s) => s.isNotEmpty).map(Uri.encodeComponent).join('/');
    // The root itself is the address as typed, which may be a file's.
    var full = tail.isEmpty ? base.path : '${base.path}/$tail';
    if (full.isEmpty || (folder && !full.endsWith('/'))) full = '$full/';
    return base.replace(path: full);
  }

  @override
  Future<void> connect() async {
    await close();
    final base = _base;
    if (base == null) {
      throw const RemoteException(RemoteErrorKind.other, "That isn't a web address. Type it as the other device shows it, like 192.168.1.20:8080.");
    }
    _auth = HttpAuthenticator(connection.username, await secrets.read('password') ?? '');
    final trust = _trust = base.scheme == 'https' ? TlsTrust(base.host, base.port, known: knownHosts) : null;
    await trust?.prepare();
    _client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 6
      ..userAgent = 'Folders'
      ..badCertificateCallback = trust == null ? null : (certificate, host, port) => trust.onBadCertificate(certificate);
    // Signs in now, and an address with no list of files shows at once.
    await list(connection.rootPath);
  }

  HttpClient get _http {
    final client = _client;
    if (client == null) throw const RemoteException(RemoteErrorKind.network, 'The connection to the server closed.');
    return client;
  }

  /// Sends a request, answering a sign-in challenge once; [stream] keeps
  /// the body for the caller to read.
  Future<_Answer> _send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    bool stream = false,
    bool follow = true,
  }) async {
    for (var attempt = 0;; attempt++) {
      final HttpClientResponse response;
      try {
        final request = await _http.openUrl(method, uri).timeout(const Duration(seconds: 30));
        request.followRedirects = follow;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        headers.forEach(request.headers.set);
        final authorization = _auth?.authorization(method, _requestTarget(uri));
        if (authorization != null) request.headers.set(HttpHeaders.authorizationHeader, authorization);
        response = await request.close().timeout(const Duration(seconds: 60));
      } catch (e) {
        throw _trust?.failure() ?? remoteError(e);
      }
      if (response.statusCode == 401 && attempt == 0 && _takeChallenge(response)) {
        await response.drain<void>().catchError((_) {});
        continue;
      }
      if (stream) return _Answer(response, '');
      try {
        // Older servers' pages may not be UTF-8: odd letters, not a failure.
        final text = await const Utf8Decoder(allowMalformed: true).bind(response).join().timeout(const Duration(seconds: 60));
        return _Answer(response, text);
      } catch (e) {
        throw remoteError(e);
      }
    }
  }

  bool _takeChallenge(HttpClientResponse response) {
    final headers = response.headers[HttpHeaders.wwwAuthenticateHeader] ?? const [];
    return _auth?.accept(HttpChallenge.parseAll(headers)) ?? false;
  }

  static String _requestTarget(Uri uri) => uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path;

  RemoteException _failure(int status, String path) {
    final name = RemotePaths.nameOf(path);
    return switch (status) {
      401 => const RemoteException(RemoteErrorKind.auth, 'The server asked for a user name and password, or refused them.'),
      403 => RemoteException(RemoteErrorKind.permission, 'The server didn\'t allow it${name.isEmpty ? '' : ' for "$name"'}.'),
      404 || 410 => RemoteException(
          RemoteErrorKind.notFound,
          name.isEmpty ? 'The address was not found on the server.' : '"$name" isn\'t there any more.',
        ),
      _ => RemoteException(RemoteErrorKind.other, 'The server answered $status.'),
    };
  }

  static RemoteException _notAFolder(String folder) => RemoteException(
        RemoteErrorKind.notFound,
        folder == '/' ? 'This address shows a file, not a list of files.' : '"${RemotePaths.nameOf(folder)}" isn\'t a folder.',
      );

  @override
  Future<List<RemoteEntry>> list(String path) async {
    final folder = RemotePaths.normalize(path);
    final uri = _uri(folder, folder: true);
    final answer = await _send('GET', uri, headers: {HttpHeaders.acceptHeader: 'text/html,*/*;q=0.5'});
    if (answer.status == 404) {
      // A file's address, as a folder's, isn't found: said as it is.
      final file = await _head(folder).catchError((Object _) => null);
      if (file != null && !file.isDirectory) throw _notAFolder(folder);
    }
    if (answer.status != 200) throw _failure(answer.status, folder);
    final type = answer.response.headers.contentType?.mimeType;
    if (type != null && type != 'text/html' && type != 'application/xhtml+xml') throw _notAFolder(folder);
    final page = answer.body;
    final List<RemoteEntry> entries;
    if (isFoldersPage(page)) {
      _folders = true;
      _uploads = page.contains('data-upload="1"');
      entries = [
        for (final item in foldersPageEntries(page))
          RemoteEntry(
            path: RemotePaths.join(folder, item.name),
            isDirectory: item.isDirectory,
            size: item.isDirectory ? 0 : item.size,
            modified: item.modified,
          ),
      ];
    } else {
      _folders ??= false;
      // Where the page ended up, as its links are relative to it.
      var shown = uri;
      for (final redirect in answer.response.redirects) {
        shown = shown.resolveUri(redirect.location);
      }
      entries = await _withDetails(folder, linkedChildren(page, shown));
    }
    _listed[folder] = (DateTime.now(), entries);
    return entries;
  }

  /// [links] in [folder], with each file's size and date from the server.
  Future<List<RemoteEntry>> _withDetails(String folder, List<({String name, bool isDirectory})> links) async {
    final details = <String, RemoteEntry>{};
    final files = [for (final link in links) if (!link.isDirectory) link.name];
    if (files.length <= _askLimit) {
      var next = 0;
      Future<void> worker() async {
        while (next < files.length) {
          final name = files[next++];
          try {
            final entry = await _head(RemotePaths.join(folder, name));
            if (entry != null) details[name] = entry;
          } on RemoteException catch (e) {
            if (e.kind == RemoteErrorKind.network || e.kind == RemoteErrorKind.auth) rethrow;
          }
        }
      }

      await Future.wait([for (var i = 0; i < 6; i++) worker()]);
    }
    return [
      for (final link in links)
        details[link.name] ?? RemoteEntry(path: RemotePaths.join(folder, link.name), isDirectory: link.isDirectory),
    ];
  }

  /// What the server says of [path] without sending it; null if it says
  /// nothing useful (no HEAD, an error page).
  Future<RemoteEntry?> _head(String path) async {
    final answer = await _send('HEAD', _uri(path), follow: false);
    final status = answer.status;
    final headers = answer.response.headers;
    // A folder linked without its slash: the server adds it.
    if (status >= 300 && status < 400) {
      final location = headers.value(HttpHeaders.locationHeader);
      final target = location == null ? null : Uri.tryParse(location);
      return target != null && target.path.endsWith('/') ? RemoteEntry(path: path, isDirectory: true) : null;
    }
    if (status == 401) throw _failure(status, path);
    if (status != 200) return null;
    DateTime? modified;
    final lastModified = headers.value(HttpHeaders.lastModifiedHeader);
    if (lastModified != null) {
      try {
        modified = HttpDate.parse(lastModified).toLocal();
      } catch (_) {}
    }
    final length = headers.contentLength;
    return RemoteEntry(
      path: path,
      isDirectory: false,
      size: length < 0 ? 0 : length,
      modified: modified,
      mimeType: headers.contentType?.mimeType,
    );
  }

  @override
  Future<RemoteEntry> stat(String path) async {
    final normal = RemotePaths.normalize(path);
    if (normal == '/') return const RemoteEntry(path: '/', isDirectory: true);
    final name = RemotePaths.nameOf(normal);
    final parent = RemotePaths.parentOf(normal);
    final listed = _listed[parent];
    List<RemoteEntry>? siblings = listed != null && DateTime.now().difference(listed.$1) < _fresh ? listed.$2 : null;
    if (siblings == null) {
      try {
        siblings = await list(parent);
      } on RemoteException catch (e) {
        if (e.kind == RemoteErrorKind.auth || e.kind == RemoteErrorKind.network) rethrow;
      }
    }
    final found = siblings?.where((e) => e.name == name).firstOrNull;
    if (found != null) {
      // Folders' pages have exact sizes; others' were asked, unless too many.
      if (found.isDirectory || _folders == true || found.size > 0) return found;
      return await _head(normal) ?? found;
    }
    // Not linked from its folder's page, or the page can't be had.
    final head = await _head(normal);
    if (head != null) return head;
    try {
      await list(normal);
      return RemoteEntry(path: normal, isDirectory: true);
    } on RemoteException catch (e) {
      if (e.kind == RemoteErrorKind.auth || e.kind == RemoteErrorKind.network) rethrow;
    }
    throw RemoteException(RemoteErrorKind.notFound, '"$name" isn\'t there any more.');
  }

  @override
  Stream<List<int>> openRead(String path, {int start = 0, int? end}) async* {
    final normal = RemotePaths.normalize(path);
    if (end != null && end <= start) return;
    final ranged = start > 0 || end != null;
    final answer = await _send(
      'GET',
      _uri(normal),
      headers: {if (ranged) HttpHeaders.rangeHeader: 'bytes=$start-${end == null ? '' : end - 1}'},
      stream: true,
    );
    final response = answer.response;
    if (answer.status != 200 && answer.status != 206) {
      await response.drain<void>().catchError((_) {});
      if (answer.status == 416) return;
      throw _failure(answer.status, normal);
    }
    // A server that ignores Range sends it all: skipped up to [start].
    var skip = answer.status == 200 ? start : 0;
    int? left = end == null ? null : end - start;
    try {
      await for (final chunk in response.timeout(const Duration(minutes: 2))) {
        var part = chunk;
        if (skip > 0) {
          if (part.length <= skip) {
            skip -= part.length;
            continue;
          }
          part = part.sublist(skip);
          skip = 0;
        }
        if (left != null) {
          if (part.length >= left) {
            if (left > 0) yield part.sublist(0, left);
            left = 0;
            break;
          }
          left -= part.length;
        }
        yield part;
      }
    } catch (e) {
      throw remoteError(e);
    }
  }

  /// Uploads into Folders' share, when the other device allows it: it keeps
  /// what's there, so a file is only ever added.
  @override
  Future<void> write(
    String path,
    Stream<List<int>> data, {
    int? length,
    bool overwrite = false,
    void Function(int sent)? onProgress,
  }) async {
    final normal = RemotePaths.normalize(path);
    final name = RemotePaths.nameOf(normal);
    final parent = RemotePaths.parentOf(normal);
    // Fresh: whether it takes files now, and what's there.
    final siblings = await list(parent);
    if (_folders != true) throw const RemoteException(RemoteErrorKind.permission, _readOnly);
    if (!_uploads) throw const RemoteException(RemoteErrorKind.permission, _noUploads);
    if (siblings.any((e) => e.name == name)) {
      throw overwrite
          ? RemoteException(RemoteErrorKind.unsupported, 'A web share can\'t replace "$name": it keeps what\'s there.')
          : RemoteException(RemoteErrorKind.alreadyExists, '"$name" is already there');
    }
    final uri = _uri(parent, folder: true).replace(query: 'upload');
    final HttpClientResponse response;
    try {
      final request = await _http.openUrl('POST', uri).timeout(const Duration(seconds: 30));
      request.followRedirects = false;
      request.headers.set('x-file-name', Uri.encodeComponent(name));
      request.headers.contentType = ContentType.binary;
      if (length != null) {
        request.contentLength = length;
      } else {
        request.headers.chunkedTransferEncoding = true;
      }
      var sent = 0;
      await request.addStream(data.map((chunk) {
        sent += chunk.length;
        onProgress?.call(sent);
        return chunk;
      }));
      response = await request.close().timeout(const Duration(minutes: 5));
    } catch (e) {
      throw e is RemoteException ? e : (_trust?.failure() ?? remoteError(e));
    }
    _listed.remove(parent);
    final body = await const Utf8Decoder(allowMalformed: true).bind(response).join().catchError((_) => '');
    if (response.statusCode == 201) return;
    String? said;
    try {
      said = (jsonDecode(body) as Map<String, Object?>)['error'] as String?;
    } catch (_) {}
    if (response.statusCode == 403) {
      throw RemoteException(RemoteErrorKind.permission, said == null ? _noUploads : '$said.');
    }
    throw RemoteException(RemoteErrorKind.other, said == null ? 'The server answered ${response.statusCode}.' : '$said.');
  }

  RemoteException get _cantChange => RemoteException(
        RemoteErrorKind.permission,
        _folders == true && _uploads ? _onlyNewFiles : _readOnly,
      );

  @override
  Future<void> createDirectory(String path) async => throw _cantChange;

  @override
  Future<void> delete(String path) async => throw _cantChange;

  @override
  Future<void> rename(String from, String to) async => throw _cantChange;

  @override
  Future<void> close() async {
    _client?.close(force: true);
    _client = null;
    _listed.clear();
  }

  /// Whether [page] is a folder of Folders' Wi-Fi sharing.
  @visibleForTesting
  static bool isFoldersPage(String page) => page.contains('/__explorer/app.js');

  static final _entry = RegExp(r'<div class="entry" data-name="([^"]*)" data-dir="([01])" data-size="(\d+)" data-mtime="(-?\d+)"');

  /// The items of a [isFoldersPage], as it marks them.
  @visibleForTesting
  static List<({String name, bool isDirectory, int size, DateTime modified})> foldersPageEntries(String page) => [
        for (final match in _entry.allMatches(page))
          if (unescapeHtml(match[1]!) case final name when _isName(name))
            (
              name: name,
              isDirectory: match[2] == '1',
              size: int.parse(match[3]!),
              modified: DateTime.fromMillisecondsSinceEpoch(int.parse(match[4]!)),
            ),
      ];

  static final _link = RegExp(r'''<a\s[^>]*?\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))''', caseSensitive: false);

  /// What's in the folder [page] shows, at [pageUri]: the links to its
  /// children, a folder's ending in `/`. Links up, elsewhere, to the page
  /// itself or with a query (sorting) aren't.
  @visibleForTesting
  static List<({String name, bool isDirectory})> linkedChildren(String page, Uri pageUri) {
    final folderPath = _decodedPath(pageUri.path);
    if (folderPath == null) return const [];
    final prefix = folderPath.endsWith('/') ? folderPath : folderPath.substring(0, folderPath.lastIndexOf('/') + 1);
    final found = <String, bool>{};
    for (final match in _link.allMatches(page)) {
      final href = unescapeHtml(match[1] ?? match[2] ?? match[3] ?? '').trim();
      if (href.isEmpty || href.startsWith('#') || href.startsWith('?')) continue;
      final Uri target;
      try {
        target = pageUri.resolve(href);
      } on FormatException {
        continue;
      }
      if (target.scheme != pageUri.scheme || target.host != pageUri.host || target.port != pageUri.port) continue;
      if (target.hasQuery) continue;
      final path = _decodedPath(target.path);
      if (path == null || !path.startsWith(prefix)) continue;
      var rest = path.substring(prefix.length);
      final isDirectory = rest.endsWith('/');
      if (isDirectory) rest = rest.substring(0, rest.length - 1);
      if (!_isName(rest)) continue;
      found.putIfAbsent(rest, () => isDirectory);
    }
    return [for (final e in found.entries) (name: e.key, isDirectory: e.value)];
  }

  static String? _decodedPath(String path) {
    try {
      return Uri.decodeFull(path);
    } catch (_) {
      // Not percent-encoded as it should be.
      return null;
    }
  }

  static bool _isName(String name) =>
      name.isNotEmpty && name != '.' && name != '..' && !name.contains('/') && !name.contains(r'\') && !name.contains('\u0000');

  static final _reference = RegExp(r'&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z]+);');
  static const _named = {'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'", 'nbsp': ' '};

  /// [text] with HTML's character references (`&amp;`, `&#39;`, `&#x2F;`)
  /// as the characters they stand for.
  @visibleForTesting
  static String unescapeHtml(String text) => text.replaceAllMapped(_reference, (m) {
        final ref = m[1]!;
        if (ref.startsWith('#')) {
          final hex = ref.length > 1 && (ref[1] == 'x' || ref[1] == 'X');
          final code = int.tryParse(ref.substring(hex ? 2 : 1), radix: hex ? 16 : 10);
          return code == null || code <= 0 || code > 0x10FFFF ? m[0]! : String.fromCharCode(code);
        }
        return _named[ref] ?? m[0]!;
      });
}

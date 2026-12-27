import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// A crash hint, never an approval. Neither the selected path nor the
/// reservation, daemon ticket or user text is written to the client profile.
/// A marker can only be matched against jobs already in an authorized status.
class DaemonReceipts {
  DaemonReceipts(String applicationDirectory, String profile)
    : _root = Directory(applicationDirectory),
      _scope = scopeFor(profile) {
    if (!_root.isAbsolute || profile.isEmpty) {
      throw const FileSystemException('Invalid receipt directory');
    }
  }

  final Directory _root;
  final String _scope;
  static String scopeFor(String profile) =>
      _hash(['daemon-profile-v1', profile]);
  static String _hash(List<String> fields) =>
      sha256.convert(utf8.encode(jsonEncode(fields))).toString();
  static final _digest = RegExp(r'^[0-9a-f]{64}$');
  static FileSystemEntityType _type(FileSystemEntity entry) {
    // On Unix, even lstat follows a final directory symlink if the path
    // ends in '/'. Directory URIs and caller-supplied roots may both do so.
    var path = entry.path;
    while (path.length > 1 && path.endsWith(Platform.pathSeparator)) {
      path = path.substring(0, path.length - 1);
    }
    return FileSystemEntity.typeSync(path, followLinks: false);
  }

  // Only accessed when a user explicitly connects. The short synchronous
  // section before confirm leaves no await between the final review and IPC.
  Directory? _directory({bool create = false}) {
    final entries = Directory.fromUri(_root.uri.resolve('daemon-pending-v1'));
    for (final dir in [_root, entries]) {
      if (_type(dir) == FileSystemEntityType.notFound) {
        if (!create) return null;
        dir.createSync(recursive: true);
      }
      if (_type(dir) != FileSystemEntityType.directory) {
        throw const FileSystemException('Unsafe receipt directory');
      }
    }
    return entries;
  }

  String _tag(String job) => _hash(['daemon-reservation-v1', _scope, job]);
  bool matches(String tag, String job) => job.isNotEmpty && tag == _tag(job);

  File _file(Directory dir, String tag) {
    if (!_digest.hasMatch(tag)) throw const FormatException('Invalid marker');
    return File.fromUri(dir.uri.resolve('$_scope.$tag'));
  }

  String? pending() {
    final dir = _directory();
    if (dir == null) return null;
    final prefix = '$_scope.';
    for (final item in dir.listSync(followLinks: false)) {
      final name = item.uri.pathSegments.last;
      if (!name.startsWith(prefix)) continue;
      final tag = name.substring(prefix.length);
      final file = _file(dir, tag);
      if (_type(file) != FileSystemEntityType.file || file.lengthSync() != 0) {
        throw const FileSystemException('Invalid receipt marker');
      }
      return tag;
    }
    return null;
  }

  String reserve(String job) {
    if (job.isEmpty || pending() != null) {
      throw StateError('Prior submission must be reconciled');
    }
    final tag = _tag(job);
    _file(_directory(create: true)!, tag).createSync(exclusive: true);
    return tag;
  }

  void clear(String tag) {
    final dir = _directory();
    if (dir == null) return;
    final file = _file(dir, tag);
    final type = _type(file);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file || file.lengthSync() != 0) {
      throw const FileSystemException('Unexpected receipt marker');
    }
    file.deleteSync();
  }
}

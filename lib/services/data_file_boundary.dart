import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Checks paths immediately before I/O. Dart's path-based file API cannot
/// exclude a concurrent replacement between a check and the system call.
final class DataFileBoundary {
  DataFileBoundary(Directory directory, {this.beforeFileAccess})
    : root = _absolute(directory.path);

  final void Function()? beforeFileAccess;

  final String root;

  static String _absolute(String path) {
    final absolute = p.absolute(path);
    if (p.split(absolute).any((segment) => segment == '..')) {
      throw const FileSystemException('Parent traversal is not allowed');
    }
    final normalized = p.normalize(absolute);
    // Darwin exposes these system paths through fixed aliases.
    if ((Platform.isMacOS || Platform.isIOS) &&
        ['/var', '/tmp'].any(
          (alias) => normalized == alias || p.isWithin(alias, normalized),
        )) {
      return '/private$normalized';
    }
    return normalized;
  }

  String _checkedPath(String path) {
    final absolute = _absolute(path);
    if (absolute != root && !p.isWithin(root, absolute)) {
      throw const FileSystemException('Path outside the data area');
    }
    return absolute;
  }

  Directory checkDirectory(String path) {
    final absolute = _checkedPath(path);
    final directory = Directory(absolute);
    if (FileSystemEntity.typeSync(absolute, followLinks: false) !=
            FileSystemEntityType.directory ||
        directory.resolveSymbolicLinksSync() != absolute) {
      throw const FileSystemException('Unexpected data directory');
    }
    return directory;
  }

  File _checkFile(String path) {
    beforeFileAccess?.call();
    final absolute = _checkedPath(path);
    if (absolute == root) throw const FileSystemException('Expected a file');
    checkDirectory(p.dirname(absolute));
    final type = FileSystemEntity.typeSync(absolute, followLinks: false);
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      throw const FileSystemException('Unexpected data file type');
    }
    if (!Platform.isWindows &&
        type == FileSystemEntityType.file &&
        (FileStat.statSync(absolute).mode & 0xf000) != 0x8000) {
      throw const FileSystemException('Expected a regular data file');
    }
    return File(absolute);
  }

  File file(String relativeName) {
    if (p.isAbsolute(relativeName)) {
      throw const FileSystemException('Expected a relative data path');
    }
    return _DataFile(this, _checkedPath(p.join(root, relativeName)));
  }

  Future<Directory> publishDirectory(
    Directory source,
    String destination,
  ) async {
    checkDirectory(source.path);
    final target = _checkedPath(destination);
    checkDirectory(p.dirname(target));
    if (FileSystemEntity.typeSync(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const FileSystemException('Recovery destination already exists');
    }
    return source.rename(target);
  }

  Future<void> removeDirectory(Directory source) async {
    final directory = checkDirectory(source.path);
    if (directory.path == root) {
      throw const FileSystemException('Cannot remove the data area');
    }
    // Recovery bundles have a flat layout. Avoid recursive removal of
    // unexpected children, and check each regular file before deletion.
    final entries = await directory.list(followLinks: false).toList();
    if (entries.any((entry) => entry is! File)) {
      throw const FileSystemException('Unexpected recovery entry');
    }
    for (final entry in entries) {
      await _DataFile(this, entry.path).delete();
    }
    await checkDirectory(directory.path).delete();
  }
}

/// Exposes the file operations used by the CSV and history paths. Every
/// operation checks the original boundary, including both sides of a rename.
final class _DataFile implements File {
  _DataFile(this.boundary, this.path);
  final DataFileBoundary boundary;
  @override
  final String path;
  File get _file => boundary._checkFile(path);
  @override
  Uri get uri => Uri.file(path);
  @override
  Directory get parent => Directory(p.dirname(path));
  @override
  Future<bool> exists() async => _file.exists();
  @override
  bool existsSync() => _file.existsSync();
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) async {
    await _file.create(recursive: recursive, exclusive: exclusive);
    return this;
  }

  @override
  Future<Uint8List> readAsBytes() async => _file.readAsBytes();
  @override
  Uint8List readAsBytesSync() => _file.readAsBytesSync();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async =>
      _file.readAsString(encoding: encoding);
  @override
  Future<List<String>> readAsLines({Encoding encoding = utf8}) async =>
      _file.readAsLines(encoding: encoding);
  @override
  Future<FileStat> stat() async => _file.stat();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    if (boundary.beforeFileAccess != null) {
      throw const FileSystemException('Guarded files do not expose raw handles');
    }
    return _file.open(mode: mode);
  }
  @override
  Future<int> length() async => _file.length();
  @override
  Future<DateTime> lastModified() async => _file.lastModified();
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    await _file.writeAsBytes(bytes, mode: mode, flush: flush);
    return this;
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await _file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
    return this;
  }

  @override
  Future<File> rename(String newPath) async {
    final source = _file;
    final destination = boundary._checkFile(newPath);
    await source.rename(destination.path);
    return _DataFile(boundary, destination.path);
  }

  @override
  Future<File> copy(String newPath) async {
    final source = _file;
    final destination = boundary._checkFile(newPath);
    await source.copy(destination.path);
    return _DataFile(boundary, destination.path);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (recursive) throw const FileSystemException('Expected a regular file');
    await _file.delete();
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

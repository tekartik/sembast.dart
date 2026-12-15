library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:sembast/src/file_system.dart' as fs;

import 'file_system_memory_impl.dart';

final FileSystemMemory _fs = FileSystemMemory();

/// In memory file system.
FileSystemMemory get fileSystemMemory => _fs;

/// In memory file system. (obsolete)
@Deprecated('since 2.4.7 2020/07/05')
FileSystemMemory get memoryFileSystem => fileSystemMemory;

/// In memory file system.
class FileSystemMemory implements fs.FileSystem {
  /// In memory file system.
  FileSystemMemory();
  final _impl = FileSystemMemoryImpl();

  @override
  fs.File file(String path) {
    return FileMemory(path, fileSystem: this);
  }

  @override
  fs.Directory directory(String path) {
    return DirectoryMemory(path, fileSystem: this);
  }

  @override
  Future<bool> isFile(String path) {
    return type(path, followLinks: true).then(
      (fs.FileSystemEntityType type) => type == fs.FileSystemEntityType.file,
    );
  }

  @override
  Future<bool> isDirectory(String path) {
    return type(path, followLinks: true).then(
      (fs.FileSystemEntityType type) =>
          type == fs.FileSystemEntityType.directory,
    );
  }

  @override
  Future<fs.FileSystemEntityType> type(
    String path, {
    bool followLinks = true,
  }) async {
    final entityImpl = _impl.getEntity(path);
    if (entityImpl != null) {
      return entityImpl.type;
    }
    return fs.FileSystemEntityType.notFound;
  }

  @override
  DirectoryMemory get currentDirectory =>
      directory(_impl.currentPath) as DirectoryMemory;

  @override
  FileMemory? get scriptFile => null;

  @override
  String toString() => 'memory';
}

/// In memory file entity.
abstract class FileSystemEntityMemory implements fs.FileSystemEntity {
  /// In memory file entity at [path] in [fileSystem] (the shared
  /// [fileSystemMemory] if not set).
  FileSystemEntityMemory(this.path, {FileSystemMemory? fileSystem})
    : fileSystem = fileSystem ?? _fs;
  @override
  final String path;

  /// The file system holding this entity.
  @override
  final FileSystemMemory fileSystem;

  FileSystemMemoryImpl get _impl => fileSystem._impl;

  @override
  Future<bool> exists() async => _impl.exists(path);

  // don't care about recursive
  @override
  Future<fs.FileSystemEntity> delete({bool recursive = false}) async {
    _impl.delete(path, recursive: recursive);
    return this;
  }

  @override
  String toString() => path;
}

/// In memory directory entity.
class DirectoryMemory extends FileSystemEntityMemory implements fs.Directory {
  /// In memory directory entity at [path] in [fileSystem] (the shared
  /// [fileSystemMemory] if not set).
  DirectoryMemory(super.path, {super.fileSystem});

  @override
  Future<DirectoryMemory> create({bool recursive = false}) async {
    _impl.createDirectory(path, recursive: recursive);
    return this;
  }

  @override
  Future<fs.FileSystemEntity> rename(String newPath) async {
    final renamed = _impl.rename(path, newPath)!;
    return DirectoryMemory(renamed.path, fileSystem: fileSystem);
  }
}

/// In memory file entity.
class FileMemory extends FileSystemEntityMemory implements fs.File {
  //_MemoryFileImpl get fileImpl => impl;
  /// In memory file entity at [path] in [fileSystem] (the shared
  /// [fileSystemMemory] if not set).
  FileMemory(super.path, {super.fileSystem});

  // don't care about recursive
  @override
  Future<fs.File> create({bool recursive = false}) async {
    _impl.createFile(path, recursive: recursive);
    return this;
  }

  // don't care about start end
  @override
  Stream<Uint8List> openRead([int? start, int? end]) => _impl.openRead(path);

  // don't care about encoding - assume UTF8
  @override
  fs.IOSink openWrite({
    fs.FileMode mode = fs.FileMode.write,
    Encoding encoding = utf8,
  }) //
  => _impl.openWrite(path, mode: mode);

  @override
  Future<fs.File> rename(String newPath) async {
    final renamed = _impl.rename(path, newPath)!;
    return FileMemory(renamed.path, fileSystem: fileSystem);
  }
}

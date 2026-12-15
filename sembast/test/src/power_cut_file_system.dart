library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart';
import 'package:sembast/src/file_system.dart';

/// A file system simulating a power cut, as a journaling file system with
/// delayed allocation (ext4) can leave it.
///
/// - The content of a file reaches the storage device only when it is
///   synced ([FileSync.sync]): a power cut reverts every file to its last
///   synced content (empty if it never was).
/// - Creating, deleting and renaming a file (its name in the folder) are
///   journaled in order. A power cut keeps them all, or loses the last ones:
///   the folder itself is never synced (dart:io cannot).
///
/// [snapshots] holds the state the storage device would have after a power
/// cut after each create, delete, rename and sync, with the journal kept
/// whole and with its last entry lost. [PowerCutFileSystem.restore] gives a
/// file system holding one of them, as found after the reboot.
class PowerCutFileSystem implements FileSystem {
  /// A file system recording a [PowerCutSnapshot] after each change.
  PowerCutFileSystem() : _recording = true;

  /// The file system found after the power cut of [snapshot].
  PowerCutFileSystem.restore(PowerCutSnapshot snapshot) : _recording = false {
    for (final entry in snapshot.files.entries) {
      _live[entry.key] = _Inode()
        ..lines = List.of(entry.value)
        ..durable = List.of(entry.value);
    }
  }

  final bool _recording;

  /// The live folder: path to file.
  final _live = <String, _Inode>{};

  /// The name changes, in order.
  final _journal = <_JournalEntry>[];

  /// A value set by the test (the number of transactions done), recorded with
  /// each journal entry and each snapshot.
  var mark = 0;

  /// The states after a power cut, in order.
  final snapshots = <PowerCutSnapshot>[];

  String _key(String path) => normalize(path);

  void _addJournal(_JournalEntry entry) {
    _journal.add(entry);
    _snapshot();
  }

  void _snapshot() {
    if (!_recording) {
      return;
    }
    for (var lost = 0; lost <= 1 && lost <= _journal.length; lost++) {
      final kept = _journal.sublist(0, _journal.length - lost);
      final folder = <String, _Inode>{};
      final renameMarks = <String, int>{};
      for (final entry in kept) {
        switch (entry) {
          case _Create(:final path, :final inode):
            folder[path] = inode;
          case _Delete(:final path):
            folder.remove(path);
          case _Rename(:final from, :final to, mark: final renameMark):
            final inode = folder.remove(from);
            if (inode != null) {
              folder[to] = inode;
              renameMarks[to] = renameMark;
            }
        }
      }
      snapshots.add(
        PowerCutSnapshot._(
          files: folder.map(
            (path, inode) => MapEntry(path, List.of(inode.durable)),
          ),
          renameMarks: renameMarks,
          mark: mark,
          lostJournalEntries: lost,
          step: _journal.length,
        ),
      );
    }
  }

  _Inode _create(String path) {
    final inode = _Inode();
    _live[path] = inode;
    _addJournal(_Create(path, inode));
    return inode;
  }

  @override
  File file(String path) => _PowerCutFile(this, path);

  @override
  Directory directory(String path) => throw UnsupportedError('directory $path');

  @override
  Future<FileSystemEntityType> type(
    String path, {
    bool followLinks = true,
  }) async => _live.containsKey(_key(path))
      ? FileSystemEntityType.file
      : FileSystemEntityType.notFound;

  @override
  Future<bool> isFile(String path) async => _live.containsKey(_key(path));

  @override
  Future<bool> isDirectory(String path) async => false;

  @override
  Directory get currentDirectory => throw UnsupportedError('currentDirectory');

  @override
  File? get scriptFile => null;

  @override
  String toString() => 'power cut';
}

/// The files found on the storage device after a power cut.
class PowerCutSnapshot {
  PowerCutSnapshot._({
    required this.files,
    required this.renameMarks,
    required this.mark,
    required this.lostJournalEntries,
    required this.step,
  });

  /// Path to lines.
  final Map<String, List<String>> files;

  /// For each path, the [PowerCutFileSystem.mark] of the last kept rename
  /// onto it.
  final Map<String, int> renameMarks;

  /// The [PowerCutFileSystem.mark] at the power cut.
  final int mark;

  /// The journal entries lost (0: all the name changes are kept).
  final int lostJournalEntries;

  /// The journal entries done before the power cut.
  final int step;

  @override
  String toString() =>
      'step $step, mark $mark, $lostJournalEntries lost journal entries, '
      'files ${files.map((path, lines) => MapEntry(basename(path), lines.length))}';
}

class _Inode {
  /// The content seen by the program.
  var lines = <String>[];

  /// The content on the storage device.
  var durable = <String>[];
}

sealed class _JournalEntry {}

class _Create extends _JournalEntry {
  _Create(this.path, this.inode);

  final String path;
  final _Inode inode;
}

class _Delete extends _JournalEntry {
  _Delete(this.path);

  final String path;
}

class _Rename extends _JournalEntry {
  _Rename(this.from, this.to, this.mark);

  final String from;
  final String to;
  final int mark;
}

class _PowerCutFile implements File, FileSync {
  _PowerCutFile(this._fs, this.path);

  final PowerCutFileSystem _fs;

  @override
  final String path;

  String get _key => _fs._key(path);

  _Inode get _inode => _fs._live[_key] ?? (throw StateError('$path not found'));

  @override
  FileSystem get fileSystem => _fs;

  @override
  Future<bool> exists() async => _fs._live.containsKey(_key);

  @override
  Future<File> create({bool recursive = false}) async {
    if (!_fs._live.containsKey(_key)) {
      _fs._create(_key);
    }
    return this;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (_fs._live.remove(_key) == null) {
      throw StateError('$path not found');
    }
    _fs._addJournal(_Delete(_key));
    return this;
  }

  @override
  Future<File> rename(String newPath) async {
    final inode = _inode;
    final to = _fs._key(newPath);
    _fs._live.remove(_key);
    _fs._live[to] = inode;
    _fs._addJournal(_Rename(_key, to, _fs.mark));
    return _PowerCutFile(_fs, newPath);
  }

  @override
  Stream<Uint8List> openRead([int? start, int? end]) async* {
    yield utf8.encode(_inode.lines.map((line) => '$line\n').join());
  }

  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding encoding = utf8}) {
    final inode = _fs._live[_key] ?? _fs._create(_key);
    if (mode == FileMode.write) {
      inode.lines = [];
    }
    return _PowerCutSink(inode);
  }

  @override
  Future<void> sync() async {
    final inode = _inode;
    inode.durable = List.of(inode.lines);
    _fs._snapshot();
  }

  @override
  String toString() => path;
}

class _PowerCutSink implements IOSink {
  _PowerCutSink(this._inode);

  final _Inode _inode;
  final _lines = <String>[];

  @override
  void writeln([Object obj = '']) {
    final text = '$obj';
    _lines.addAll(text.isEmpty ? [''] : const LineSplitter().convert(text));
  }

  @override
  Future<void> close() async {
    _inode.lines.addAll(_lines);
    _lines.clear();
  }
}

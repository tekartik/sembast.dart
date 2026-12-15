import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart';
import 'package:sembast/src/file_system.dart';
import 'package:sembast/src/memory/file_system_memory.dart';
import 'package:sembast/src/sembast_fs.dart';

import 'src/power_cut_file_system.dart';
import 'test_common.dart';

void main() {
  final fs = memoryFileSystemContext.fs;
  group('compact', () {
    // The compacted file must be on the storage device before it replaces
    // the database file, and the database file is never deleted: otherwise a
    // power cut shortly after can leave an empty database (#411).
    var store = StoreRef<int, String>.main();
    late _RecordingFileSystem recordingFs;
    late DatabaseFactory factory;
    var dbPath = join('.dart_tool', 'sembast', 'test', 'compact_sync.db');

    setUp(() async {
      recordingFs = _RecordingFileSystem(FileSystemMemory());
      factory = DatabaseFactoryFs(recordingFs);
      await factory.deleteDatabase(dbPath);
    });

    test('sync then rename', () async {
      var db = await factory.openDatabase(dbPath);
      await store.record(1).put(db, 'test1');
      recordingFs.calls.clear();
      await db.compact();
      var calls = recordingFs.calls;
      expect(
        calls,
        containsAllInOrder([
          'write ~compact_sync.db',
          'close ~compact_sync.db',
          'sync ~compact_sync.db',
          'rename ~compact_sync.db compact_sync.db',
        ]),
      );
      // Nothing between the sync and the rename.
      expect(calls.sublist(calls.indexOf('sync ~compact_sync.db')), [
        'sync ~compact_sync.db',
        'rename ~compact_sync.db compact_sync.db',
      ]);
      expect(calls, isNot(contains('delete compact_sync.db')));
      await db.close();

      db = await factory.openDatabase(dbPath);
      expect(await store.record(1).get(db), 'test1');
      await db.close();
    });

    test('recover at open', () async {
      var db = await factory.openDatabase(dbPath);
      await store.record(1).put(db, 'test1');
      await db.close();
      // As after a crash between the delete and the rename of an older
      // version: only the compacted file is there.
      await recordingFs
          .file(dbPath)
          .rename(join(dirname(dbPath), '~compact_sync.db'));
      recordingFs.calls.clear();

      db = await factory.openDatabase(dbPath);
      expect(
        recordingFs.calls,
        containsAllInOrder([
          'sync ~compact_sync.db',
          'rename ~compact_sync.db compact_sync.db',
        ]),
      );
      expect(await store.record(1).get(db), 'test1');
      await db.close();
    });
  });

  group('power cut', () {
    // A power cut after any change of the files: the database found after
    // the reboot holds the first records written, and at least those of the
    // last compaction that the storage device kept (#411).
    test('compaction', () async {
      var store = StoreRef<int, String>.main();
      var dbPath = join('.dart_tool', 'sembast', 'test', 'power_cut.db');
      var fs = PowerCutFileSystem();
      var db = await DatabaseFactoryFs(fs).openDatabase(dbPath);
      for (var i = 1; i <= 6; i++) {
        await store.record(i).put(db, 'value $i');
        fs.mark = i;
        if (i.isEven) {
          await db.compact();
        }
      }
      await db.close();

      expect(fs.snapshots, hasLength(greaterThan(10)));
      for (final snapshot in fs.snapshots) {
        final restored = await DatabaseFactoryFs(
          PowerCutFileSystem.restore(snapshot),
        ).openDatabase(dbPath);
        final records = await store.find(
          restored,
          finder: Finder(sortOrders: [SortOrder(Field.key)]),
        );
        await restored.close();
        final count = records.length;
        final reason = '$snapshot, found ${records.map((r) => r.key).toList()}';
        expect(records.map((r) => r.key), [
          for (var i = 1; i <= count; i++) i,
        ], reason: reason);
        expect(records.map((r) => r.value), [
          for (var i = 1; i <= count; i++) 'value $i',
        ], reason: reason);
        expect(
          count,
          greaterThanOrEqualTo(snapshot.renameMarks[normalize(dbPath)] ?? 0),
          reason: reason,
        );
        expect(count, lessThanOrEqualTo(snapshot.mark), reason: reason);
      }
    });
  });

  group('fs_storage', () {
    // The memory file system stores text: a line cannot be corrupted (non
    // utf8), it is read as written. The io test writes non utf8 bytes.
    test('text lines', () async {
      var storage = FsDatabaseStorage(
        fs,
        join('.dart_tool', 'sembast', 'test', 'corrupted_non_utf8.db'),
      );
      await storage.delete();
      await storage.findOrCreate();
      await storage.appendLine(String.fromCharCodes([195, 9]));

      expect(await storage.readLines().first, String.fromCharCodes([195, 9]));
      expect(
        await storage.readSafeLines().first,
        String.fromCharCodes([195, 9]),
      );

      await storage.delete();
      await storage.appendLines([
        '1',
        String.fromCharCodes([195, 9]),
        '2',
      ]);

      var lines = await storage.readSafeLines().toList();
      expect(lines, [
        '1',
        String.fromCharCodes([195, 9]),
        '2',
      ]);
      await storage.delete();
      await storage.appendLines([
        'first\r\n2',
        String.fromCharCodes([195, 9, 10, 51]),
        'éà',
      ]);

      lines = await storage.readSafeLines().toList();
      expect(lines, [
        'first',
        '2',
        String.fromCharCodes([195, 9]),
        '3',
        'éà',
      ]);
    });
  });
}

/// Wraps a file system and records the calls that change a file
/// (`<call> <file name>`). Its files implement [FileSync], as the io ones do.
class _RecordingFileSystem implements FileSystem {
  _RecordingFileSystem(this._fs);

  final FileSystem _fs;

  /// The calls recorded, in order.
  final calls = <String>[];

  @override
  File file(String path) => _RecordingFile(this, _fs.file(path));

  @override
  Directory directory(String path) => _fs.directory(path);

  @override
  Future<FileSystemEntityType> type(String path, {bool followLinks = true}) =>
      _fs.type(path, followLinks: followLinks);

  @override
  Future<bool> isFile(String path) => _fs.isFile(path);

  @override
  Future<bool> isDirectory(String path) => _fs.isDirectory(path);

  @override
  Directory get currentDirectory => _fs.currentDirectory;

  @override
  File? get scriptFile => _fs.scriptFile;
}

class _RecordingFile implements File, FileSync {
  _RecordingFile(this._fs, this._file);

  final _RecordingFileSystem _fs;
  final File _file;

  String get _name => basename(_file.path);

  void _record(String call) => _fs.calls.add('$call $_name');

  @override
  String get path => _file.path;

  @override
  FileSystem get fileSystem => _fs;

  @override
  Future<bool> exists() => _file.exists();

  @override
  Future<File> create({bool recursive = false}) async {
    _record('create');
    await _file.create(recursive: recursive);
    return this;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    _record('delete');
    await _file.delete(recursive: recursive);
    return this;
  }

  @override
  Future<File> rename(String newPath) async {
    _fs.calls.add('rename $_name ${basename(newPath)}');
    return _RecordingFile(_fs, await _file.rename(newPath));
  }

  @override
  Stream<Uint8List> openRead([int? start, int? end]) =>
      _file.openRead(start, end);

  @override
  IOSink openWrite({FileMode mode = FileMode.write, Encoding encoding = utf8}) {
    _record('write');
    return _RecordingIOSink(
      this,
      _file.openWrite(mode: mode, encoding: encoding),
    );
  }

  @override
  Future<void> sync() async => _record('sync');
}

class _RecordingIOSink implements IOSink {
  _RecordingIOSink(this._file, this._sink);

  final _RecordingFile _file;
  final IOSink _sink;

  @override
  void writeln([Object obj = '']) => _sink.writeln(obj);

  @override
  Future<void> close() async {
    await _sink.close();
    _file._record('close');
  }
}

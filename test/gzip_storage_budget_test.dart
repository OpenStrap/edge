import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/compute/derivation_engine.dart';
import 'package:openstrap_edge/compute/profile.dart';
import 'package:openstrap_edge/data/disk_space.dart';
import 'package:openstrap_edge/import/import_container.dart';
import 'package:openstrap_edge/import/noop_import.dart';

const _gib = 1024 * 1024 * 1024;
const _reserve = 512 * 1024 * 1024;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('gzip storage budget (#1031)', () {
    test('admits the reported 5.5 GB backup when storage permits', () {
      expect(gzipInflateByteLimit(12 * _gib), 6 * _gib);
      expect(gzipInflateByteLimit(12 * _gib), greaterThan(5.5 * _gib));
    });

    test('reserves half the free space for the merge', () {
      expect(gzipInflateByteLimit(4 * _gib), 2 * _gib);
      expect(gzipInflateByteLimit(100 * _gib), 50 * _gib);
    });

    test('keeps at least 512 MiB free even on a nearly full device', () {
      expect(gzipInflateByteLimit(_reserve + 123), 123);
      expect(gzipInflateByteLimit(_reserve), 0);
      expect(gzipInflateByteLimit(0), 0);
      expect(gzipInflateByteLimit(-1), 0);
    });

    test('unknown capacity retains the bounded fallback', () {
      expect(gzipInflateByteLimit(null), 2 * _gib);
    });
  });

  group('storage-aware gzip extraction', () {
    const channel = MethodChannel('openstrap/storage');
    late Directory tmp;
    late Directory output;
    int? availableBytes;
    final calls = <MethodCall>[];

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('gzip_storage_budget_');
      output = await Directory('${tmp.path}/output').create();
      availableBytes = 12 * _gib;
      calls.clear();
      debugFreeDiskBytes = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return availableBytes;
          });
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      debugFreeDiskBytes = null;
      await tmp.delete(recursive: true);
    });

    Future<File> compressed(List<int> bytes) =>
        File('${tmp.path}/backup.db.gz').writeAsBytes(gzip.encode(bytes));

    for (final entry in <String, Future<Object?> Function(String)>{
      'NOOP resolution': resolveNoopDatabase,
      'backup detection': isEdgeBackup,
      'NOOP import': (path) =>
          NoopImporter.importFile(path, const Profile(), DerivationEngine()),
    }.entries) {
      for (final budget in [0, 64 * 1024]) {
        test(
          '${entry.key} preserves a storage failure with budget $budget',
          () async {
            final source = await (await compressed(
              Uint8List(256 * 1024),
            )).rename('${tmp.path}/renamed.gz');
            final scratch = await Directory('${tmp.path}/scratch').create();
            availableBytes = _reserve + budget;

            await IOOverrides.runZoned(
              () => expectLater(
                entry.value(source.path),
                throwsA(
                  isA<ImportStorageException>().having(
                    (e) => e.message,
                    'message',
                    contains('Free up space'),
                  ),
                ),
              ),
              getSystemTempDirectory: () => scratch,
            );

            expect(calls, hasLength(1), reason: 'do not retry as CSV');
            expect(scratch.listSync(), isEmpty);
            expect(await source.exists(), isTrue);
          },
        );
      }
    }

    test(
      'queries the extraction volume and accepts the exact budget',
      () async {
        final body = Uint8List(64 * 1024);
        body[0] = 1;
        body[body.length - 1] = 255;
        final source = await compressed(body);
        availableBytes = _reserve + body.length;

        final path = await inflateGzip(source.path, output);

        expect(await File(path!).readAsBytes(), body);
        expect(calls, hasLength(1));
        expect(calls.single.method, 'freeBytes');
        expect(calls.single.arguments, {'path': output.path});
        expect(await source.exists(), isTrue);
      },
    );

    test('concurrent inflates wait before sampling free space', () async {
      final source = await compressed(Uint8List(64 * 1024));
      final secondOutput = await Directory('${tmp.path}/second').create();
      final entered = Completer<void>();
      final release = Completer<void>();
      var queries = 0;
      var firstWrittenAtSecondQuery = false;
      debugFreeDiskBytes = () async {
        queries++;
        if (queries == 1) {
          entered.complete();
          await release.future;
        } else {
          firstWrittenAtSecondQuery = await File(
            '${output.path}/backup.db',
          ).exists();
        }
        return 12 * _gib;
      };
      final first = inflateGzip(source.path, output);
      await entered.future;
      final second = inflateGzip(source.path, secondOutput);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(queries, 1);
      } finally {
        release.complete();
        await Future.wait([first, second]);
      }
      expect(queries, 2);
      expect(firstWrittenAtSecondQuery, isTrue);
    });

    test(
      'refuses before writing when the device has no safe headroom',
      () async {
        final source = await compressed([1, 2, 3]);
        availableBytes = _reserve;

        await expectLater(
          inflateGzip(source.path, output),
          throwsA(
            isA<ImportStorageException>().having(
              (e) => e.message,
              'message',
              contains('Free up space'),
            ),
          ),
        );
        expect(output.listSync(), isEmpty);
        expect(await source.exists(), isTrue);
      },
    );

    test(
      'an over-budget stream is refused and its partial output removed',
      () async {
        final source = await compressed(Uint8List(256 * 1024));
        final original = await source.readAsBytes();
        availableBytes = _reserve + 64 * 1024;

        await expectLater(
          inflateGzip(source.path, output),
          throwsA(
            isA<ImportStorageException>().having(
              (e) => e.message,
              'message',
              contains('Not enough free storage'),
            ),
          ),
        );
        expect(output.listSync(), isEmpty);
        expect(await source.readAsBytes(), original);
      },
    );

    test(
      'a disk-full write reports storage failure and removes partial output',
      () async {
        final source = await compressed(Uint8List(256 * 1024));
        final destination = File('${output.path}/backup.db');
        await IOOverrides.runZoned(
          () => expectLater(
            inflateGzip(source.path, output),
            throwsA(
              isA<ImportStorageException>().having(
                (e) => e.message,
                'message',
                contains('Free up space'),
              ),
            ),
          ),
          createFile: (path) {
            if (path == source.path) return source;
            if (path == destination.path) return _DiskFullFile(destination);
            throw StateError('Unexpected file: $path');
          },
        );
        expect(output.listSync(), isEmpty);
        expect(await source.exists(), isTrue);
      },
    );

    test(
      'small files still work when the native channel is unavailable',
      () async {
        final source = await compressed([1, 2, 3]);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);

        final path = await inflateGzip(source.path, output);

        expect(await File(path!).readAsBytes(), [1, 2, 3]);
      },
    );

    test('non-gzip files do not query storage or create output', () async {
      final source = await File('${tmp.path}/plain.csv').writeAsString('a,b');

      expect(await inflateGzip(source.path, output), isNull);
      expect(calls, isEmpty);
      expect(output.listSync(), isEmpty);
    });

    test(
      'a real 5.5 GiB stream passes the old limit and wrapped ISIZE',
      () async {
        const blockSize = 1024 * 1024;
        const blocks = 5632;
        const length = blocks * blockSize;
        final head = Uint8List(blockSize)
          ..setRange(0, 16, 'SQLite format 3\x00'.codeUnits);
        final zeros = Uint8List(blockSize);
        final tail = Uint8List(blockSize)..[blockSize - 1] = 123;
        Stream<List<int>> content() async* {
          yield head;
          for (var i = 1; i < blocks - 1; i++) {
            yield zeros;
          }
          yield tail;
        }

        final source = File('${tmp.path}/large.db.gz');
        await content().transform(gzip.encoder).pipe(source.openWrite());
        final encoded = await source.open();
        try {
          await encoded.setPosition(await encoded.length() - 4);
          final isize = ByteData.sublistView(await encoded.read(4));
          expect(isize.getUint32(0, Endian.little), length % 0x100000000);
        } finally {
          await encoded.close();
        }

        availableBytes = null;
        await expectLater(
          inflateGzip(source.path, output),
          throwsA(
            isA<ImportStorageException>().having(
              (e) => e.message,
              'message',
              contains('2 GiB safety limit'),
            ),
          ),
        );
        expect(output.listSync(), isEmpty);

        availableBytes = 12 * _gib;
        final path = await inflateGzip(source.path, output);

        expect(await File(path!).length(), length);
        final restored = await File(path).open();
        try {
          expect(await restored.read(16), 'SQLite format 3\x00'.codeUnits);
          await restored.setPosition(length - 1);
          expect(await restored.readByte(), 123);
        } finally {
          await restored.close();
        }
      },
      skip: Platform.environment['LARGE_GZIP_PROBE'] != '1'
          ? 'set LARGE_GZIP_PROBE=1 with at least 6 GiB of temporary disk space'
          : false,
      timeout: const Timeout(Duration(minutes: 10)),
    );
  });
}

class _DiskFullFile extends Fake implements File {
  _DiskFullFile(this.file);

  final File file;

  @override
  IOSink openWrite({
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
  }) => _DiskFullSink(file.openWrite(mode: mode, encoding: encoding));

  @override
  Future<bool> exists() => file.exists();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
}

class _DiskFullSink extends Fake implements IOSink {
  _DiskFullSink(this.sink);

  final IOSink sink;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await sink.addStream(stream.take(1));
    throw const FileSystemException(
      'write failed',
      '',
      OSError('No space left on device', 28),
    );
  }

  @override
  Future<void> close() async {
    await sink.close();
  }
}

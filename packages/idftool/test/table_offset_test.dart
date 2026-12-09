import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:esptool/esptool.dart';
import 'package:idftool/idftool.dart';
import 'package:test/test.dart';

/// A bootloader image for [chip]: a valid ESP image of one segment, its
/// checksum, no hash.
Uint8List bootloaderImage(EspChip chip, {int segmentLength = 0x100}) {
  final length = ((ImageHeader.size + 8 + segmentLength + 1 + 15) & ~15);
  final image = Uint8List(length);
  final view = ByteData.sublistView(image);
  image[0] = ImageHeader.magic;
  image[1] = 1; // segments
  image[8] = ImageHeader.wpPinDisabled;
  view.setUint16(12, chip.imageChipId, Endian.little);
  view.setUint32(ImageHeader.size, 0x403c8000, Endian.little); // load address
  view.setUint32(ImageHeader.size + 4, segmentLength, Endian.little);
  var checksum = ImageMetadata.checksumMagic;
  for (final b in Uint8List.sublistView(image, ImageHeader.size + 8, ImageHeader.size + 8 + segmentLength)) {
    checksum ^= b;
  }
  image[length - 1] = checksum;
  return image;
}

const layout = 'nvs, data, nvs, , 0x6000\nfactory, app, factory, , 1M\n';

PartitionTable csvTable(int tableOffset) => PartitionTable.fromCsv(layout, partitionTableOffset: tableOffset);

/// An [EspLoader] over an in-memory flash, as the stub sees it.
class FakeLoader extends EspLoader {
  FakeLoader(this.flash, {this.fakeChip = EspChip.esp32s3}) : super(_NoTransport());

  final Uint8List flash;
  final EspChip fakeChip;
  final writes = <int>[];

  @override
  EspChip? get chip => fakeChip;

  @override
  Future<Uint8List> readFlash(int offset, int length, {void Function(int read, int total)? onProgress}) async =>
      Uint8List.fromList(Uint8List.sublistView(flash, offset, offset + length));

  @override
  Future<void> writeFlash(int offset, Uint8List data,
      {void Function(int written, int total)? onProgress, bool? compress, bool finish = true, bool reboot = false}) async {
    writes.add(offset);
    flash.setRange(offset, offset + data.length, data);
  }

  @override
  Future<String> flashMd5(int addr, int size) async => md5.convert(Uint8List.sublistView(flash, addr, addr + size)).toString();

  @override
  Future<void> eraseRegion(int offset, int size) async => flash.fillRange(offset, offset + size, 0xFF);
}

class _NoTransport extends EspTransport {
  @override
  Stream<List<int>> get input => const Stream.empty();
  @override
  Future<void> write(Uint8List data) async {}
}

/// 4 MB of erased flash with an S3 bootloader at 0 and [table] at
/// [tableOffset].
Uint8List flashWith({PartitionTable? table, int tableOffset = 0x8000}) {
  final flash = Uint8List(0x400000)..fillRange(0, 0x400000, 0xFF);
  final bootloader = bootloaderImage(EspChip.esp32s3);
  flash.setRange(0, bootloader.length, bootloader);
  if (table != null) {
    final binary = table.toBinary();
    flash.setRange(tableOffset, tableOffset + binary.length, binary);
  }
  return flash;
}

Future<Uint8List> Function(int, int) reader(Uint8List flash) =>
    (offset, length) async => Uint8List.fromList(Uint8List.sublistView(flash, offset, offset + length));

void main() {
  group('the table search', () {
    test('takes the first table in the first 128 KiB of flash', () async {
      expect(await findPartitionTable(reader(flashWith(table: csvTable(0x10000), tableOffset: 0x10000))), 0x10000);
      final moved = csvTable(0x10000).toBinary();
      final both = flashWith(table: csvTable(0x8000))..setRange(0x10000, 0x10000 + moved.length, moved);
      expect(await findPartitionTable(reader(both)), 0x8000, reason: 'the lowest wins');
      expect(await findPartitionTable(reader(flashWith(table: csvTable(0x1f000), tableOffset: 0x1f000))), 0x1f000);
      expect(await findPartitionTable(reader(flashWith(table: csvTable(0x20000), tableOffset: 0x20000))), isNull,
          reason: 'past the first 128 KiB');
      expect(await findPartitionTable(reader(flashWith())), isNull);
    });

    test('does not take a copy of a table inside its own layout for it', () {
      final table = csvTable(0x8000);
      expect(isPrimaryTableAt(table.toBinary(), 0x8000), isTrue);
      expect(isPrimaryTableAt(table.toBinary(), 0xa000), isFalse, reason: 'inside its own nvs');
      expect(isPrimaryTableAt(Uint8List(PartitionTable.size)..fillRange(0, PartitionTable.size, 0xFF), 0x8000), isFalse);
    });

    test('in a whole-flash image, whatever its chip', () async {
      expect(await findPartitionTableInImage(Uint8List.sublistView(flashWith(table: csvTable(0x10000), tableOffset: 0x10000), 0, 0x20000)),
          0x10000);
      final esp32 = Uint8List(0x30000)..fillRange(0, 0x30000, 0xFF);
      final bootloader = bootloaderImage(EspChip.esp32);
      final table = csvTable(0x1f000).toBinary();
      esp32
        ..setRange(0x1000, 0x1000 + bootloader.length, bootloader)
        ..setRange(0x1f000, 0x1f000 + table.length, table);
      expect(await findPartitionTableInImage(esp32), 0x1f000);
    });
  });

  group('IdfDevice', () {
    test('reads the table it finds', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith(table: csvTable(0x10000), tableOffset: 0x10000)));
      expect(device.partitionTableOffset, 0x10000);
      expect((await device.partitionTable()).findByName('nvs')!.offset, 0x11000);
      expect((await device.resolver()).bootloaderEntry!.size, 0x10000);
    });

    test('looks in the same place whatever the chip', () async {
      for (final chip in [EspChip.esp32, EspChip.esp32s3, EspChip.esp32p4]) {
        final device = await IdfDevice.open(FakeLoader(flashWith(table: csvTable(0x1f000), tableOffset: 0x1f000), fakeChip: chip));
        expect(device.partitionTableOffset, 0x1f000, reason: chip.name);
      }
    });

    test('finds the offset on its first table read', () async {
      final device = IdfDevice(FakeLoader(flashWith(table: csvTable(0x10000), tableOffset: 0x10000)));
      expect(await device.partitionTable(), hasLength(2));
      expect(device.partitionTableOffset, 0x10000);
    });

    test('without a table says none is in the first 128 KiB', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith()));
      expect(device.partitionTableReadOffset, isNull);
      expect(device.partitionTable(),
          throwsA(isA<IdfToolException>().having((e) => e.message, 'message', 'No partition table in the first 128 KiB of the device')));
      expect(await readDeviceTable(device), isNull);
    });

    test('says erased flash at an explicit offset is erased, not an empty table', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith()), partitionTableOffset: 0x10000);
      expect(device.partitionTable(),
          throwsA(isA<IdfToolException>().having((e) => e.message, 'message', contains('at 0x10000: the flash there is erased'))));
    });

    test('without a table writes one at 0x8000', () async {
      final loader = FakeLoader(flashWith());
      final device = await IdfDevice.open(loader);
      expect(device.partitionTableOffset, 0x8000);
      await device.writePartitionTable(csvTable(0x8000));
      expect(loader.writes, [0x8000]);
      expect(device.partitionTableReadOffset, 0x8000);
      expect((await device.partitionTable(refresh: true)).findByName('nvs')!.offset, 0x9000);
    });

    test('without a table takes a bundle without a move', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith()));
      final bundle = FlashBundle.fromZip(_zip({
        'partition_table.csv': csvTable(0x10000).toCsv().codeUnits,
        'manifest.json': jsonEncode({'partition_table_offset': '0x10000'}).codeUnits,
      }));
      final check = await checkBundleOnDevice(device, bundle);
      expect(check.tableMoves, isFalse);
      expect(check.tableOffset, 0x10000);
    });

    test('goes by an explicit offset without looking', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith(table: csvTable(0x10000), tableOffset: 0x10000)), partitionTableOffset: 0x8000);
      expect(device.partitionTableOffset, 0x8000);
    });

    test('writeImage refuses an image without a table in its first 128 KiB', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith(table: csvTable(0x8000))));
      final image = Uint8List.sublistView(flashWith(table: csvTable(0x20000), tableOffset: 0x20000), 0, 0x30000);
      expect(device.writeImage(image, erase: false),
          throwsA(isA<IdfToolException>().having((e) => e.message, 'message', 'No partition table in the first 128 KiB of the image')));
    });

    test("writeImage takes the table it finds in the image", () async {
      final image = flashWith(table: csvTable(0x10000), tableOffset: 0x10000);
      final device = await IdfDevice.open(FakeLoader(flashWith(table: csvTable(0x8000))));
      await device.writeImage(Uint8List.sublistView(image, 0, 0x20000), erase: false);
      expect(device.partitionTableOffset, 0x10000);
      expect((await device.partitionTable(refresh: true)).findByName('nvs')!.offset, 0x11000);
    });
  });

  group('a manifest partition_table_offset', () {
    Uint8List manifest(Object tableOffset, [Map<String, Object> more = const {}]) =>
        Uint8List.fromList(jsonEncode({'partition_table_offset': tableOffset, ...more}).codeUnits);

    test('is a sector-aligned offset, as a string or a number', () {
      expect(FlashManifest.fromJson({'partition_table_offset': '0x10000'}).tableOffset, 0x10000);
      expect(FlashManifest.fromJson({'partition_table_offset': 0x10000}).tableOffset, 0x10000);
      expect(FlashManifest.fromJson({'partition_table_offset': 0x10000}).toJson()['partition_table_offset'], '0x10000');
      for (final bad in ['0x10001', 'sixteen', 0, true, <int>[]]) {
        expect(() => FlashManifest.fromJson({'partition_table_offset': bad}), throwsA(isA<IdfToolException>()), reason: '$bad');
      }
    });

    test('lays out a CSV table for where it puts it', () {
      final bundle = readBundle(_zip({'partition_table.csv': layout.codeUnits, 'manifest.json': manifest('0x10000')}));
      expect(bundle.partitionTableOffset, 0x10000);
      expect(bundle.declaredPartitionTableOffset, 0x10000);
      expect(bundle.table!.findByName('nvs')!.offset, 0x11000);
      expect(readBundle(_zip({'manifest.json': manifest('0x10000')})).declaredPartitionTableOffset, isNull, reason: 'no table');
      final undeclared = readBundle(_zip({'partition_table.csv': layout.codeUnits}), partitionTableOffset: 0x9000);
      expect(undeclared.table!.findByName('nvs')!.offset, 0xa000, reason: "laid out for the device's");
    });

    test('that moves the table makes it a difference, even where the layout matches', () {
      final moved = FlashBundle.fromZip(_zip({'partition_table.csv': csvTable(0x10000).toCsv().codeUnits, 'manifest.json': manifest('0x10000')}));
      final check = checkBundle(moved, csvTable(0x10000), deviceTableOffset: 0x8000, tableOffset: 0x10000);
      expect(check.tableMoves, isTrue);
      expect(check.tableMatches, isFalse);
      expect(check.differences.single.describe(), 'moved 0x8000 → 0x10000');
      expect(check.canKeepLayout, isFalse);
      expect(check.automaticChoice, TableChoice.update);
      final noTable = FlashBundle.fromZip(_zip({'manifest.json': manifest('0x10000', {'ops': [{'op': 'clear-boot'}]})}));
      expect(checkBundle(noTable, csvTable(0x8000), deviceTableOffset: 0x8000, tableOffset: 0x10000).blocker, contains('carries no table'));
    });

    test('moves the table, and the old one is erased', () async {
      final loader = FakeLoader(flashWith(table: csvTable(0x8000)));
      final device = await IdfDevice.open(loader);
      final bundle = FlashBundle.fromZip(_zip({'partition_table.csv': csvTable(0x10000).toCsv().codeUnits, 'manifest.json': manifest('0x10000')}));
      expect((await checkBundleOnDevice(device, bundle)).tableMoves, isTrue);
      final log = <String>[];
      await runFlashBundle(device, bundle, log: log.add);
      expect(log, ['partition table written at 0x10000', 'old partition table at 0x8000 erased']);
      expect(isErased(Uint8List.sublistView(loader.flash, 0x8000, 0x9000)), isTrue);
      expect((await IdfDevice.open(loader)).partitionTableOffset, 0x10000);
    });

    test("erases a bundle's old table only once its bootloader is in", () async {
      final loader = FakeLoader(flashWith(table: csvTable(0x8000)));
      final device = await IdfDevice.open(loader);
      final bundle = FlashBundle.fromZip(_zip({
        'partition_table.csv': csvTable(0x10000).toCsv().codeUnits,
        'bootloader.bin': bootloaderImage(EspChip.esp32s3),
        'manifest.json': manifest('0x10000'),
      }));
      final log = <String>[];
      await runFlashBundle(device, bundle, log: log.add);
      expect(log[0], 'partition table written at 0x10000');
      expect(log[1], startsWith('bootloader: '));
      expect(log[2], 'old partition table at 0x8000 erased');
    });

    test('that matches where the table is writes nothing', () async {
      final loader = FakeLoader(flashWith(table: csvTable(0x10000), tableOffset: 0x10000));
      final device = await IdfDevice.open(loader);
      final bundle = FlashBundle.fromZip(_zip({'partition_table.csv': layout.codeUnits, 'manifest.json': manifest(0x10000)}));
      final log = <String>[];
      await runFlashBundle(device, bundle, log: log.add);
      expect(log.single, 'partition table already matches; not written');
      expect(loader.writes, isEmpty);
    });

    test('is refused where the layout is required', () async {
      final device = await IdfDevice.open(FakeLoader(flashWith(table: csvTable(0x8000))));
      final bundle = FlashBundle.fromZip(_zip({
        'partition_table.csv': csvTable(0x10000).toCsv().codeUnits,
        'manifest.json': manifest('0x10000', {'table': 'require'}),
      }));
      expect((await checkBundleOnDevice(device, bundle)).blocker, isNotNull);
    });
  });

  group('runFlashBundle', () {
    test('lays a bundle CSV out for where the device has its table', () async {
      final loader = FakeLoader(flashWith(table: csvTable(0x10000), tableOffset: 0x10000));
      final device = await IdfDevice.open(loader);
      final bundle = FlashBundle.fromZip(_zip({'partition_table.csv': layout.codeUnits}));
      expect(bundle.contents.table!.findByName('nvs')!.offset, 0x9000, reason: 'laid out offline for 0x8000');
      expect((await checkBundleOnDevice(device, bundle)).tableMatches, isTrue);
      final log = <String>[];
      await runFlashBundle(device, bundle, log: log.add);
      expect(log.single, 'partition table already matches; not written');
      expect(loader.writes, isEmpty);
    });
  });
}

/// A ZIP of [files] as given.
Uint8List _zip(Map<String, List<int>> files) => encodeBundle(files: {for (final e in files.entries) e.key: Uint8List.fromList(e.value)});

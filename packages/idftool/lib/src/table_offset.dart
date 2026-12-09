/// Where the partition table is: at an explicit offset, else where one is
/// found in the first 128 KiB of flash ([findPartitionTable]). A table
/// placed on a chip without one goes at ESP-IDF's default, 0x8000.
library;

import 'dart:typed_data';

import 'package:esptool/esptool.dart';

import 'partition_table.dart';

/// Every flash offset a chip's ROM boots its bootloader from, lowest first.
final List<int> bootloaderOffsets = (EspChip.values.map((c) => c.bootloaderFlashOffset).toSet().toList()..sort());

/// How much of the start of flash is looked through for the partition table.
const tableSearchSize = 0x20000;

/// Whether [data], read at [offset], is a partition table in use there:
/// valid, not empty, and laying its partitions out past itself. A copy of a
/// table kept in one of its own partitions (as an OTA table update stages
/// one) is not.
bool isPrimaryTableAt(Uint8List data, int offset) {
  if (!PartitionTable.isBinary(data)) return false;
  final PartitionTable table;
  try {
    table = PartitionTable.fromBinary(data);
  } on Exception {
    return false;
  }
  final partitions = table.where((p) => !p.isPrimaryBootloader && !p.isPrimaryPartitionTable);
  return partitions.isNotEmpty && partitions.every((p) => p.offset >= offset + PartitionTable.size);
}

/// Where the partition table is: the first one ([isPrimaryTableAt]) on a
/// sector in the first 128 KiB of flash, read through [read]. The lowest
/// wins, as a table is moved by writing the new one before the bootloader
/// that reads it. `null` if there is none.
Future<int?> findPartitionTable(Future<Uint8List> Function(int offset, int length) read) async {
  for (var offset = 0; offset < tableSearchSize; offset += 0x1000) {
    if (!PartitionTable.isBinary(await read(offset, 2))) continue;
    if (isPrimaryTableAt(await read(offset, PartitionTable.size), offset)) return offset;
  }
  return null;
}

/// [findPartitionTable] in the whole-flash [image].
Future<int?> findPartitionTableInImage(Uint8List image) {
  Future<Uint8List> read(int offset, int length) async {
    final out = Uint8List(length)..fillRange(0, length, 0xFF);
    if (offset < image.length) out.setRange(0, length.clamp(0, image.length - offset), image, offset);
    return out;
  }

  return findPartitionTable(read);
}

/// Whether [data] is all erased flash (0xFF).
bool isErased(Uint8List data) => data.every((b) => b == 0xFF);

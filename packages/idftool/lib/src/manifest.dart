import 'dart:typed_data';

import 'package:esptool/esptool.dart';

import 'bundle.dart';
import 'device.dart';
import 'flash/differential.dart';
import 'int_literal.dart';
import 'nvs/nvs.dart';
import 'partition_table.dart';
import 'table_check.dart';

/// The optional `manifest.json` of a bundle: a name, description and target
/// chip, plus what the filename convention (see `bundle.dart`) cannot say, as
/// an `ops` list run after the file operations the bundle's names imply.
///
/// ```json
/// {
///   "name": "MS5 v0.17.0",
///   "description": "Field update: new app, reset the channel",
///   "chip": "esp32s3",
///   "table": "ask",
///   "partition_table_match": "used",
///   "ops": [
///     {"op": "set-nvs", "partition": "nvs_cfg", "set": {"cfg:channel": "string:stable"}},
///     {"op": "clear-boot"}
///   ]
/// }
/// ```
///
/// `table` says what to do when the bundle's `partition_table.csv` differs
/// from the device's: `update` it (the default), `ask` the person flashing,
/// or `require` a compatible device and never write it (see [TablePolicy]).
/// `partition_table_match` says what compatible means: the `exact` layout (the
/// default), or only the partitions the bundle `used` (see [TableMatch]),
/// in which case the device's own layout may be kept. A table that already
/// matches is not written either way.
///
/// Ops map onto [IdfDevice]: `write` (`partition`, `file`), `erase`
/// (`partition`), `set-nvs` (`partition`, `set` map of `ns:key` →
/// `type:value`, `delete` list of `ns:key`), `write-fs` (`partition`,
/// `file`), `edit-fs` (`partition`, `put` map of path in the filesystem →
/// file in the bundle, `delete` list of paths), `set-boot` (`partition`),
/// `clear-boot`. The table, bootloader and app are files, never ops. The
/// same ZIP is what the python single-use executables consume.
class FlashManifest {
  const FlashManifest({this.name, this.description, this.chip, this.tablePolicy, this.tableMatch, this.tableOffset, this.ops = const []});

  final String? name;
  final String? description;

  /// The chip the bundle targets (e.g. `esp32s3`); checked against the
  /// connected device before anything is written. `null` skips the check.
  final EspChip? chip;

  /// What to do when the bundle's table differs from the device's; `null`
  /// means [TablePolicy.update].
  final TablePolicy? tablePolicy;

  /// Which differences from the device's table matter; `null` means
  /// [TableMatch.exact].
  final TableMatch? tableMatch;

  /// Where the bundle's table goes (`partition_table_offset`, `"0x10000"` or
  /// a number); `null` leaves it where the device's table is.
  final int? tableOffset;

  /// Run after the file operations.
  final List<FlashStep> ops;

  static const fileName = 'manifest.json';

  factory FlashManifest.fromJson(Map<String, dynamic> json) {
    final name = json['name'];
    if (name != null && (name is! String || name.isEmpty)) throw IdfToolException('manifest.json: "name" must be a non-empty string');
    final chipName = json['chip'];
    EspChip? chip;
    if (chipName != null) {
      if (chipName is! String) throw IdfToolException('manifest.json: "chip" must be a string');
      chip = EspChip.values.where((c) => c.name.toLowerCase().replaceAll('-', '') == chipName.toLowerCase().replaceAll('-', '')).firstOrNull;
      if (chip == null) throw IdfToolException("manifest.json: unknown chip '$chipName'");
    }
    final TablePolicy? tablePolicy;
    final TableMatch? tableMatch;
    try {
      tablePolicy = json['table'] == null ? null : TablePolicy.parse(json['table']);
    } on IdfToolException catch (e) {
      throw IdfToolException('manifest.json: "table": ${e.message}');
    }
    try {
      tableMatch = json['partition_table_match'] == null ? null : TableMatch.parse(json['partition_table_match']);
    } on IdfToolException catch (e) {
      throw IdfToolException('manifest.json: "partition_table_match": ${e.message}');
    }
    return FlashManifest(
        name: name as String?,
        description: json['description'] as String?,
        chip: chip,
        tablePolicy: tablePolicy,
        tableMatch: tableMatch,
        tableOffset: json['partition_table_offset'] == null ? null : _tableOffset(json['partition_table_offset']),
        ops: _ops(json));
  }

  static int _tableOffset(Object? value) {
    final offset = switch (value) {
      int v => v,
      String v => tryParseIntLiteral(v),
      _ => null,
    };
    if (offset == null || offset <= 0 || offset % 0x1000 != 0) {
      throw IdfToolException('manifest.json: "partition_table_offset" must be a flash offset on a sector boundary, e.g. "0x10000"');
    }
    return offset;
  }

  static List<FlashStep> _ops(Map<String, dynamic> json) {
    final raw = json['ops'];
    if (raw == null) return const [];
    if (raw is! List || raw.isEmpty) throw IdfToolException('manifest.json: "ops" must be a non-empty list');
    final ops = <FlashStep>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is! Map<String, dynamic>) throw IdfToolException('manifest.json: op ${i + 1} must be an object');
      try {
        ops.add(FlashStep.fromJson(item));
      } on IdfToolException catch (e) {
        throw IdfToolException('manifest.json: op ${i + 1}: ${e.message}');
      }
    }
    return ops;
  }

  Map<String, dynamic> toJson() => {
        if (name != null) 'name': name,
        if (description != null) 'description': description,
        if (chip != null) 'chip': chip!.name.toLowerCase().replaceAll('-', ''),
        if (tablePolicy != null) 'table': tablePolicy!.keyword,
        if (tableMatch != null) 'partition_table_match': tableMatch!.keyword,
        if (tableOffset != null) 'partition_table_offset': hex(tableOffset!),
        if (ops.isNotEmpty) 'ops': [for (final s in ops) s.toJson()],
      };
}

/// One operation of a [FlashBundle]: implied by a file, or a manifest op.
sealed class FlashStep {
  const FlashStep();

  String get op;

  /// What the step will do, for the pre-flight outline.
  String describe();

  /// Files in the bundle this step needs.
  List<String> get files => const [];

  Map<String, dynamic> toJson();

  /// A manifest op. The steps files imply (table, bootloader, app) are not ops.
  static FlashStep fromJson(Map<String, dynamic> j) {
    final op = j['op'];
    if (op is! String) throw IdfToolException('"op" is required');
    String file() => _string(j, 'file');
    String partition() => _string(j, 'partition');
    return switch (op) {
      'write' => WritePartitionStep(partition(), file()),
      'erase' => EraseStep(partition()),
      'write-fs' => WriteFsStep(partition(), file()),
      'edit-fs' => EditFsStep(
          partition(),
          put: {for (final e in ((j['put'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}'},
          delete: [for (final d in (j['delete'] as List?) ?? const []) '$d'],
        ),
      'set-boot' => SetBootStep(partition()),
      'clear-boot' => const ClearBootStep(),
      'set-nvs' => SetNvsStep(
          partition: j['partition'] as String?,
          set: {for (final e in ((j['set'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}'},
          delete: [for (final d in (j['delete'] as List?) ?? const []) '$d'],
        ),
      _ => throw IdfToolException("unknown op '$op'"),
    };
  }

  static String _string(Map<String, dynamic> j, String key) {
    final v = j[key];
    if (v is! String || v.isEmpty) throw IdfToolException('"$key" is required for op \'${j['op']}\'');
    return v;
  }
}

class FactoryStep extends FlashStep {
  const FactoryStep(this.file);
  final String file;
  @override
  String get op => 'factory';
  @override
  String describe() => 'Flash $file to the factory partition (or ota_0) and boot it';
  @override
  List<String> get files => [file];
  @override
  Map<String, dynamic> toJson() => {'op': op, 'file': file};
}

class OtaStep extends FlashStep {
  const OtaStep(this.file);
  final String file;
  @override
  String get op => 'ota';
  @override
  String describe() => 'Write $file to the next OTA slot and switch to it';
  @override
  List<String> get files => [file];
  @override
  Map<String, dynamic> toJson() => {'op': op, 'file': file};
}

class WriteTableStep extends FlashStep {
  const WriteTableStep(this.file, {this.policy = TablePolicy.update});
  final String file;

  /// What to do when the device's table differs (one that matches is left alone).
  final TablePolicy policy;
  @override
  String get op => 'write-table';
  @override
  String describe() => switch (policy) {
        TablePolicy.update => 'Replace the partition table with $file if it differs',
        TablePolicy.ask => 'Replace the partition table with $file if it differs, once agreed',
        TablePolicy.require => 'Require the partition table in $file',
      };
  @override
  List<String> get files => [file];
  @override
  Map<String, dynamic> toJson() => {'op': op, 'file': file};
}

class WriteBootloaderStep extends FlashStep {
  const WriteBootloaderStep(this.file);
  final String file;
  @override
  String get op => 'write-bootloader';
  @override
  String describe() => "Write $file at the chip's bootloader offset";
  @override
  List<String> get files => [file];
  @override
  Map<String, dynamic> toJson() => {'op': op, 'file': file};
}

class WritePartitionStep extends FlashStep {
  const WritePartitionStep(this.partition, this.file);
  final String partition;
  final String file;
  @override
  String get op => 'write';
  @override
  String describe() => 'Write $file to partition $partition';
  @override
  List<String> get files => [file];
  @override
  Map<String, dynamic> toJson() => {'op': op, 'partition': partition, 'file': file};
}

class EraseStep extends FlashStep {
  const EraseStep(this.partition);
  final String partition;
  @override
  String get op => 'erase';
  @override
  String describe() => 'Erase partition $partition';
  @override
  Map<String, dynamic> toJson() => {'op': op, 'partition': partition};
}

class WriteFsStep extends FlashStep {
  const WriteFsStep(this.partition, this.file);
  final String partition;
  final String file;
  @override
  String get op => 'write-fs';
  @override
  String describe() => 'Write filesystem image $file to partition $partition';
  @override
  List<String> get files => [file];
  @override
  Map<String, dynamic> toJson() => {'op': op, 'partition': partition, 'file': file};
}

/// Put and delete single files in a filesystem partition: the partition is
/// read, the changes applied and a fresh image written back (SPIFFS and FAT;
/// LittleFS images cannot be built yet).
class EditFsStep extends FlashStep {
  EditFsStep(this.partition, {this.put = const {}, this.delete = const []}) {
    if (put.isEmpty && delete.isEmpty) throw IdfToolException('edit-fs needs "put" and/or "delete"');
  }
  final String partition;

  /// Path in the filesystem → file in the bundle.
  final Map<String, String> put;
  final List<String> delete;
  @override
  String get op => 'edit-fs';
  @override
  String describe() {
    final what = [
      if (put.isNotEmpty) 'put ${put.keys.join(', ')}',
      if (delete.isNotEmpty) 'delete ${delete.join(', ')}',
    ].join('; ');
    return 'Update files in $partition: $what';
  }

  @override
  List<String> get files => put.values.toList();
  @override
  Map<String, dynamic> toJson() => {'op': op, 'partition': partition, if (put.isNotEmpty) 'put': put, if (delete.isNotEmpty) 'delete': delete};
}

class SetBootStep extends FlashStep {
  const SetBootStep(this.partition);
  final String partition;
  @override
  String get op => 'set-boot';
  @override
  String describe() => 'Boot from $partition';
  @override
  Map<String, dynamic> toJson() => {'op': op, 'partition': partition};
}

class ClearBootStep extends FlashStep {
  const ClearBootStep();
  @override
  String get op => 'clear-boot';
  @override
  String describe() => 'Clear the OTA selection so the factory app boots';
  @override
  Map<String, dynamic> toJson() => {'op': op};
}

class SetNvsStep extends FlashStep {
  SetNvsStep({this.partition, this.set = const {}, this.delete = const []}) {
    if (set.isEmpty && delete.isEmpty) throw IdfToolException('set-nvs needs "set" and/or "delete"');
  }
  final String? partition;

  /// `ns:key` → `type:value` (or bare value when the key already exists).
  final Map<String, String> set;
  final List<String> delete;
  @override
  String get op => 'set-nvs';
  @override
  String describe() {
    final what = [
      for (final e in set.entries) '${e.key} = ${e.value}',
      for (final d in delete) 'delete $d',
    ].join(', ');
    return 'Update NVS${partition == null ? '' : ' ($partition)'}: $what';
  }

  List<NvsEdit> get edits => [
        for (final e in set.entries) parseNvsManifestEntry(e.key, e.value),
        for (final d in delete) parseNvsDeleteSpec(d),
      ];
  @override
  Map<String, dynamic> toJson() =>
      {'op': op, if (partition != null) 'partition': partition, if (set.isNotEmpty) 'set': set, if (delete.isNotEmpty) 'delete': delete};
}

/// A bundle ZIP resolved into the steps that flash it: the operations its
/// filenames imply (table, bootloader, `@factory`/`@ota`, named
/// partitions) followed by the manifest's `ops`. Every referenced file is
/// checked to be present.
class FlashBundle {
  const FlashBundle({
    required this.name,
    this.description,
    this.chip,
    required this.steps,
    required this.contents,
    required this.files,
  });

  /// The manifest's name, or the bundle's own filename.
  final String name;
  final String? description;

  /// The manifest's chip, or the chip the bundle's app or bootloader image
  /// was built for. `null` when neither says.
  final EspChip? chip;
  final List<FlashStep> steps;
  final BundleContents contents;

  /// Every entry, by its full name in the ZIP.
  final Map<String, Uint8List> files;

  FlashManifest? get manifest => contents.manifest;

  /// [source] names the bundle when the manifest does not. The table
  /// offsets only shape the outline; `write-table` re-reads the table
  /// against the connected device's geometry.
  static FlashBundle fromZip(
    Uint8List zip, {
    String source = 'bundle',
    int partitionTableOffset = PartitionTable.defaultOffset,
    int? primaryBootloaderOffset,
  }) {
    final contents = readBundle(zip, partitionTableOffset: partitionTableOffset, primaryBootloaderOffset: primaryBootloaderOffset);
    final manifest = contents.manifest;
    final steps = <FlashStep>[
      if (contents.tableFile case final f?) WriteTableStep(f, policy: manifest?.tablePolicy ?? TablePolicy.update),
      if (contents.bootloader != null) const WriteBootloaderStep('bootloader.bin'),
      if (contents.factoryApp != null) const FactoryStep('${bundleRolePrefix}factory.bin'),
      if (contents.otaApp != null) const OtaStep('${bundleRolePrefix}ota.bin'),
      for (final name in contents.partitions.keys) WritePartitionStep(name, '$name.bin'),
      ...?manifest?.ops,
    ];
    if (steps.isEmpty) {
      throw IdfToolException('Nothing to flash: no partition_table, bootloader.bin, ${bundleRolePrefix}factory.bin, '
          '${bundleRolePrefix}ota.bin or <name>.bin, and no ${FlashManifest.fileName} ops');
    }
    final files = contents.files;
    for (final step in steps) {
      for (final name in step.files) {
        if (!files.containsKey(name)) throw IdfToolException("${step.op}: file '$name' is not in the bundle");
      }
    }
    final stem = source.toLowerCase().endsWith('.zip') ? source.substring(0, source.length - 4) : source;
    return FlashBundle(
      name: manifest?.name ?? stem,
      description: manifest?.description,
      chip: manifest?.chip ?? _imageChip(contents.factoryApp) ?? _imageChip(contents.otaApp) ?? _imageChip(contents.bootloader),
      steps: steps,
      contents: contents,
      files: files,
    );
  }

  static EspChip? _imageChip(Uint8List? image) {
    final id = image == null ? null : ImageMetadata.fromBytesOrNull(image)?.header.chipId?.value;
    return id == null ? null : EspChip.values.where((c) => c.imageChipId == id).firstOrNull;
  }

  Uint8List file(String name) => files[name] ?? (throw IdfToolException("File '$name' is not in the bundle"));

  /// This bundle with its CSV table laid out for where it will go on
  /// [device] ([IdfDevice.partitionTableOffsetFor]), when [fromZip] laid it
  /// out for somewhere else.
  FlashBundle forDevice(IdfDevice device) {
    final tableFile = contents.tableFile;
    if (tableFile == null) return this;
    final offset =
        device.partitionTableOffsetFor(bootloader: contents.bootloader, declared: contents.declaredPartitionTableOffset).offset;
    final bytes = file(tableFile);
    if (offset == contents.partitionTableOffset || PartitionTable.isBinary(bytes)) return this;
    final table = parsePartitionTable(bytes,
        source: tableFile, partitionTableOffset: offset, primaryBootloaderOffset: device.primaryBootloaderOffset);
    return FlashBundle(
        name: name, description: description, chip: chip, steps: steps, contents: contents.withTable(table, offset), files: files);
  }
}

/// Check [bundle] ([FlashBundle.forDevice]) against [device]'s table, and
/// against where the bundle puts the table (see [checkBundle]).
Future<BundleCheck> checkBundleOnDevice(IdfDevice device, FlashBundle bundle, {int? flashSize}) async {
  bundle = bundle.forDevice(device);
  final deviceTable = await readDeviceTable(device);
  return checkBundle(bundle, deviceTable,
      flashSize: flashSize,
      deviceTableOffset: deviceTable == null ? null : device.partitionTableReadOffset,
      tableOffset: device
          .partitionTableOffsetFor(bootloader: bundle.contents.bootloader, declared: bundle.contents.declaredPartitionTableOffset)
          .offset);
}

/// Progress of a [runFlashBundle]: which step is running (0-based) and the
/// byte progress inside it.
typedef FlashStepCallback = void Function(int index, FlashStep step);

/// Run every step of [bundle] against [device], in order. Throws on the
/// first failure; [onStep] fires as each step starts.
///
/// Before anything is written the bundle is checked against the device's
/// table ([checkBundle]): a partition it names that will not exist, a named
/// write or erase that collides with a role file, or an incompatible table
/// under [TablePolicy.require], stops it there. So does an app or bootloader
/// image built for another chip. For a
/// differing table under [TablePolicy.ask], [chooseTable] decides: update it,
/// keep the device's (where [BundleCheck.canKeepLayout]), or `null` to flash
/// nothing (as without a callback). A table that already matches, or one
/// that is kept, is not written. With the device's [flashSize] (from
/// `EspLoader.attachFlash`), a table that doesn't fit in it stops it too.
///
/// The table goes where the manifest's `partition_table_offset` says, else
/// where the bundle's `bootloader.bin` records it, else where the device's
/// bootloader does, else where the device's table is; a bundle that moves it
/// writes its table there even when the layout matches
/// ([BundleCheck.tableMoves]), and the old table is erased once the bundle's
/// bootloader, if it has one, is in. A table placed away from where the
/// bootloader records it is refused unless [force].
///
/// [nvsKeys] decrypt and re-encrypt the partition for `set-nvs` steps on an
/// encrypted NVS partition. Keys never come from the bundle itself.
Future<void> runFlashBundle(
  IdfDevice device,
  FlashBundle bundle, {
  FlashStepCallback? onStep,
  ProgressCallback? onProgress,
  WriteStrategy strategy = WriteStrategy.differential,
  NvsKeys? nvsKeys,
  void Function(String message)? log,
  Future<TableChoice?> Function(BundleCheck check)? chooseTable,
  int? flashSize,
  bool force = false,
}) async {
  if (bundle.chip != null && device.chip != bundle.chip) {
    throw IdfToolException('This bundle is for ${bundle.chip!.name}, but the connected device is a ${device.chip.name}');
  }
  bundle = bundle.forDevice(device);
  final check = await checkBundleOnDevice(device, bundle, flashSize: flashSize);
  if (check.blocker case final blocker?) throw IdfToolException(blocker);
  final choice = check.automaticChoice ?? await chooseTable?.call(check);
  if (choice == null || (choice == TableChoice.keep && check.tableChanges && !check.canKeepLayout)) {
    throw IdfToolException("The device's partition layout differs and updating it was not agreed");
  }
  final table = check.table ?? check.deviceTable;
  final declared = bundle.contents.declaredPartitionTableOffset;
  final bootloader = bundle.contents.bootloader;
  // A table placed away from where its bootloader records it is refused before anything is written.
  if (bundle.contents.table != null) device.partitionTableOffsetFor(bootloader: bootloader, declared: declared, writing: true, force: force);
  // Erased once nothing left to write could still need it: after the bootloader, if the bundle has one.
  final staleTable = check.tableMoves ? check.deviceTableOffset : null;
  Future<void> eraseStaleTable() async {
    if (staleTable != null && await device.eraseStalePartitionTable(staleTable)) {
      log?.call('old partition table at ${hex(staleTable)} erased');
    }
  }

  for (final step in bundle.steps) {
    switch (step) {
      case FactoryStep(:final file) || OtaStep(:final file):
        device.validateImageChip(bundle.file(file), appRequired: true);
      case WriteBootloaderStep(:final file):
        device.validateBootloader(bundle.file(file));
      case WritePartitionStep(:final partition, :final file):
        final data = bundle.file(file);
        final p = table?.findByName(partition);
        // An erased slot (as a dump saves an unused OTA partition) has no app to check.
        if (p != null && p.isApp && data.any((b) => b != 0xFF)) device.validateImageChip(data, appRequired: true);
        if (p?.isPrimaryBootloader ?? partition == 'bootloader') device.validateBootloader(data);
      default:
    }
  }
  for (var i = 0; i < bundle.steps.length; i++) {
    final step = bundle.steps[i];
    onStep?.call(i, step);
    String outcome(WriteOutcome o) => o.skipped ? 'already in flash' : 'wrote ${o.written} bytes in ${o.runs} region${o.runs == 1 ? '' : 's'}';
    switch (step) {
      case FactoryStep(:final file):
        log?.call('factory: ${outcome(await device.factory(bundle.file(file), strategy: strategy, onProgress: onProgress))}');
      case OtaStep(:final file):
        final r = await device.ota(bundle.file(file), strategy: strategy, onProgress: onProgress);
        log?.call('${r.partition.name}: ${outcome(r.outcome)}; boot slot switched');
      case WriteTableStep(:final file):
        final table = parsePartitionTable(bundle.file(file),
            source: file,
            partitionTableOffset: device.partitionTableOffsetFor(bootloader: bootloader, declared: declared).offset,
            primaryBootloaderOffset: device.primaryBootloaderOffset);
        if (check.tableMatches) {
          log?.call('partition table already matches; not written');
        } else if (choice == TableChoice.keep) {
          log?.call("partition table differs outside this update's partitions; the device's is kept");
        } else {
          await device.writePartitionTable(table, flashSize: flashSize, declared: declared, bootloader: bootloader, force: force);
          log?.call('partition table written at ${hex(device.partitionTableOffset)}');
          if (bootloader == null) await eraseStaleTable();
        }
      case WriteBootloaderStep(:final file):
        final entry = (await device.resolver()).bootloaderEntry ??
            (throw IdfToolException('The bootloader offset of ${device.chip.name} is not known'));
        log?.call('bootloader: ${outcome(await device.writePartition(entry.name, bundle.file(file), strategy: strategy, onProgress: onProgress))}');
        await eraseStaleTable();
      case WritePartitionStep(:final partition, :final file):
        log?.call('$partition: ${outcome(await device.writePartition(partition, bundle.file(file), strategy: strategy, onProgress: onProgress))}');
      case EraseStep(:final partition):
        await device.erasePartition(partition);
        log?.call('$partition erased');
      case WriteFsStep(:final partition, :final file):
        log?.call('$partition: ${outcome(await device.writeFs(bundle.file(file), partitionName: partition, strategy: strategy, onProgress: onProgress))}');
      case EditFsStep(:final partition, :final put, :final delete):
        final r = await device.editFs(
          partitionName: partition,
          put: {for (final e in put.entries) e.key: bundle.file(e.value)},
          delete: delete,
          strategy: strategy,
          onProgress: onProgress,
        );
        log?.call('$partition: ${r.put} file(s) put, ${r.deleted} deleted; ${outcome(r.outcome)}');
        for (final m in r.missing) {
          log?.call('$partition: $m was not there to delete');
        }
      case SetBootStep(:final partition):
        await device.setBoot(partition);
        log?.call('boot slot set to $partition');
      case ClearBootStep():
        await device.clearBoot();
        log?.call('boot slot cleared');
      case SetNvsStep():
        final r = await device.editNvs(step.edits, partitionName: step.partition, keys: nvsKeys, onProgress: onProgress);
        for (final c in r.result.changes) {
          log?.call(describeNvsChange(c));
        }
    }
  }
}

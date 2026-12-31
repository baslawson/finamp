import 'dart:typed_data';

import 'package:finamp/models/finamp_models.dart';
import 'package:hive_ce/hive.dart';
// Encoding one value on its own isn't in Hive's public interface: a box always holds whole ones.
// ignore: implementation_imports
import 'package:hive_ce/src/binary/binary_reader_impl.dart';
// ignore: implementation_imports
import 'package:hive_ce/src/binary/binary_writer_impl.dart';

/// The main settings one by one, by the field numbers they're stored with, each in the app's own storage format.
abstract final class SettingsFields {
  static Map<int, Uint8List> of(FinampSettings settings) {
    final writer = _FieldWriter();
    FinampSettingsAdapter().write(writer, settings);
    return {
      for (final MapEntry(:key, :value) in writer.fields.entries)
        key: Uint8List.fromList((BinaryWriterImpl(Hive)..write(value)).toBytes()),
    };
  }

  /// [settings] with these [fields] instead of its own. Throws when one can't be read.
  static FinampSettings replace(FinampSettings settings, Map<int, Uint8List> fields) {
    final writer = _FieldWriter();
    FinampSettingsAdapter().write(writer, settings);
    return FinampSettingsAdapter().read(
      _FieldReader({
        ...writer.fields,
        for (final MapEntry(:key, :value) in fields.entries) key: BinaryReaderImpl(value, Hive).read(),
      }),
    );
  }
}

/// Takes what the adapter writes: how many fields there are, then each one's number and value.
class _FieldWriter implements BinaryWriter {
  final fields = <int, Object?>{};
  int? _count, _field;

  @override
  void writeByte(int byte) => _count == null ? _count = byte : _field = byte;

  @override
  void write<T>(T value, {bool withTypeId = true}) => fields[_field!] = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError("${invocation.memberName}");
}

class _FieldReader implements BinaryReader {
  _FieldReader(this._fields) : _numbers = _fields.keys.toList();
  final Map<int, Object?> _fields;
  final List<int> _numbers;
  int _next = -1;

  @override
  int readByte() => _next < 0 ? _numbers.length + (_next = 0) : _numbers[_next];

  @override
  dynamic read([int? typeId]) => _fields[_numbers[_next++]];

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError("${invocation.memberName}");
}

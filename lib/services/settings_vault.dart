import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:cryptography/cryptography.dart';

enum SettingsVaultProblem {
  /// The password is wrong, or the contents were damaged: the encryption can't tell them apart.
  wrongPassword,

  /// Made by a version of the app this one doesn't understand.
  unreadable,
}

class SettingsVaultException implements Exception {
  const SettingsVaultException(this.problem);
  final SettingsVaultProblem problem;

  @override
  String toString() => "SettingsVaultException(${problem.name})";
}

/// Encrypts synced settings, so the server hub that keeps them can't read them.
///
/// Every device makes the same key from the password and the [salt]. That's slow on purpose, so it's done once and the
/// key is kept, not the password.
class SettingsVault {
  SettingsVault._(this.salt, this.key);

  /// As kept by a device.
  factory SettingsVault.fromJson(Map<String, dynamic> json) =>
      SettingsVault._(base64Decode(json["salt"] as String), base64Decode(json["key"] as String));

  final Uint8List salt, key;

  Map<String, String> toJson() => {"salt": base64Encode(salt), "key": base64Encode(key)};

  static final _magic = ascii.encode("FINAMP+V");
  static const _saltLength = 16, _nonceLength = 12, _macLength = 16;
  static final _headerLength = _magic.length + 1 + _saltLength;

  /// Far more than any settings, against ones made to unpack into gigabytes.
  static const _largest = 64 * 1024 * 1024;

  /// For a new [password].
  static Future<SettingsVault> create(String password) => _derive(_random(_saltLength), password);

  /// For [settings] made by [seal] on another device. Throws a [SettingsVaultException] if [password] isn't the one.
  static Future<SettingsVault> unlock(Uint8List settings, String password) async {
    final vault = await _derive(_saltOf(settings), password);
    await vault.open(settings);
    return vault;
  }

  static Uint8List _random(int length) {
    final random = Random.secure();
    return Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(256)]);
  }

  // Argon2id as OWASP advises: 19 MB, 2 passes. Another choice would need another format number.
  static Future<SettingsVault> _derive(Uint8List salt, String password) async => SettingsVault._(
    salt,
    await Isolate.run(() async {
      final key = await Argon2id(
        memory: 19456,
        parallelism: 1,
        iterations: 2,
        hashLength: 32,
      ).deriveKeyFromPassword(password: password, nonce: salt);
      return Uint8List.fromList(await key.extractBytes());
    }),
  );

  static Uint8List _saltOf(Uint8List settings) {
    if (settings.length < _headerLength + _nonceLength + _macLength) {
      throw const SettingsVaultException(SettingsVaultProblem.unreadable);
    }
    for (var i = 0; i <= _magic.length; i++) {
      if (settings[i] != (i < _magic.length ? _magic[i] : 1)) {
        throw const SettingsVaultException(SettingsVaultProblem.unreadable);
      }
    }
    return Uint8List.fromList(settings.sublist(_magic.length + 1, _headerLength));
  }

  /// "FINAMP+V", format (1 byte) and salt (16), then nonce (12), the JSON in [settings] packed and encrypted with
  /// AES-256-GCM, and its tag (16), which covers what's before it too.
  Future<Uint8List> seal(Object settings) {
    final header = Uint8List(_headerLength)
      ..setAll(0, _magic)
      ..[_magic.length] = 1
      ..setAll(_magic.length + 1, salt);
    final key = this.key;
    return Isolate.run(
      () async => Uint8List.fromList([
        ...header,
        ...await _encrypt(key, gzip.encode(utf8.encode(jsonEncode(settings))), header),
      ]),
    );
  }

  Future<Object?> open(Uint8List settings) async {
    _saltOf(settings);
    final key = this.key, headerLength = _headerLength;
    return Isolate.run(() async {
      final packed = await _decrypt(
        key,
        Uint8List.sublistView(settings, headerLength),
        Uint8List.sublistView(settings, 0, headerLength),
      );
      try {
        final json = BytesBuilder(copy: false);
        await for (final part in gzip.decoder.bind(Stream.value(packed))) {
          json.add(part);
          if (json.length > _largest) throw const FormatException("Too large");
        }
        return jsonDecode(utf8.decode(json.takeBytes()));
      } catch (_) {
        throw const SettingsVaultException(SettingsVaultProblem.unreadable);
      }
    });
  }

  /// What a file with these [contents] is called on the hub: the same for each device, and saying nothing about them.
  String fileName(List<int> contents) =>
      hashes.Hmac(hashes.sha256, [...key, ...ascii.encode("names")]).convert(contents).toString();

  Future<Uint8List> sealFile(String name, Uint8List contents) {
    final key = this.key;
    return Isolate.run(() => _encrypt(key, contents, utf8.encode("file:$name")));
  }

  /// Throws when it isn't the file called [name].
  Future<Uint8List> openFile(String name, Uint8List file) {
    final key = this.key;
    return Isolate.run(() => _decrypt(key, file, utf8.encode("file:$name")));
  }

  static Future<Uint8List> _encrypt(Uint8List key, List<int> contents, List<int> covered) async {
    final box = await AesGcm.with256bits().encrypt(
      contents,
      secretKey: SecretKey(key),
      nonce: _random(_nonceLength),
      aad: covered,
    );
    return (BytesBuilder(copy: false)
          ..add(box.nonce)
          ..add(box.cipherText)
          ..add(box.mac.bytes))
        .takeBytes();
  }

  static Future<Uint8List> _decrypt(Uint8List key, Uint8List contents, List<int> covered) async {
    if (contents.length < _nonceLength + _macLength) {
      throw const SettingsVaultException(SettingsVaultProblem.unreadable);
    }
    final end = contents.length - _macLength;
    try {
      return Uint8List.fromList(
        await AesGcm.with256bits().decrypt(
          SecretBox(
            Uint8List.sublistView(contents, _nonceLength, end),
            nonce: Uint8List.sublistView(contents, 0, _nonceLength),
            mac: Mac(Uint8List.sublistView(contents, end)),
          ),
          secretKey: SecretKey(key),
          aad: covered,
        ),
      );
    } on SecretBoxAuthenticationError {
      throw const SettingsVaultException(SettingsVaultProblem.wrongPassword);
    }
  }
}

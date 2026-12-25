/// Phone: files holding what was derived from a data file (a reference
/// table's binary index and restricted playground rows), so
/// a later start restores them instead of parsing the file again.
///
/// One file per list, tagged with a key that changes whenever its source
/// changes (data stamp, pack sizes and dates, app build, format versions); a
/// file whose key doesn't match is ignored and rewritten. Synchronous: run
/// from a background isolate. Every failure means "no cached copy".
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const _magic = 0x56524451; // "QDRV" little-endian
const derivedFileFormat = 1;
const _headWords = 4; // magic, format, key length, section count

/// The sections stored in the file at [path] under [key], as views into one
/// buffer (each 8-byte aligned), or null (missing, other key, corrupt).
List<Uint8List>? readDerivedFile(String path, String key) {
  try {
    final f = File(path);
    if (!f.existsSync()) return null;
    final bytes = f.readAsBytesSync();
    if (bytes.lengthInBytes < _headWords * 4 || bytes.offsetInBytes % 8 != 0) return null;
    final head = bytes.buffer.asUint32List(bytes.offsetInBytes, _headWords);
    if (head[0] != _magic || head[1] != derivedFileFormat) return null;
    final keyLen = head[2], count = head[3];
    var at = _headWords * 4;
    final k = utf8.encode(key);
    if (keyLen != k.length || at + _pad8(keyLen) + 8 * count > bytes.length) return null;
    for (var i = 0; i < keyLen; i++) {
      if (bytes[at + i] != k[i]) return null;
    }
    at += _pad8(keyLen);
    final lens = ByteData.sublistView(bytes, at, at + 8 * count);
    at += 8 * count;
    final out = <Uint8List>[];
    for (var i = 0; i < count; i++) {
      final len = lens.getUint64(8 * i, Endian.little);
      if (at + _pad8(len) > bytes.length) return null;
      out.add(Uint8List.sublistView(bytes, at, at + len));
      at += _pad8(len);
    }
    return at == bytes.length ? out : null; // nothing cut off, nothing extra
  } catch (_) {
    return null;
  }
}

/// Writes [sections] (each given as parts that are concatenated) under [key]
/// to [path] atomically (unique temp file + rename). Errors (e.g. a full
/// disk) are ignored: the caller still has the data.
void writeDerivedFile(String path, String key, List<List<Uint8List>> sections) {
  final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.part');
  RandomAccessFile? raf;
  try {
    tmp.parent.createSync(recursive: true);
    final k = utf8.encode(key);
    final lens = ByteData(8 * sections.length);
    for (var i = 0; i < sections.length; i++) {
      lens.setUint64(8 * i, sections[i].fold<int>(0, (s, p) => s + p.length), Endian.little);
    }
    final head = Uint32List.fromList([_magic, derivedFileFormat, k.length, sections.length]);
    raf = tmp.openSync(mode: FileMode.write);
    raf.writeFromSync(head.buffer.asUint8List());
    raf.writeFromSync(k);
    raf.writeFromSync(Uint8List(_pad8(k.length) - k.length));
    raf.writeFromSync(lens.buffer.asUint8List());
    for (final s in sections) {
      var len = 0;
      for (final p in s) {
        raf.writeFromSync(p);
        len += p.length;
      }
      raf.writeFromSync(Uint8List(_pad8(len) - len));
    }
    raf.flushSync();
    raf.closeSync();
    raf = null;
    tmp.renameSync(path);
  } catch (_) {
    try {
      raf?.closeSync();
    } catch (_) {}
    try {
      if (tmp.existsSync()) tmp.deleteSync();
    } catch (_) {}
  }
}

int _pad8(int x) => (x + 7) & ~7;

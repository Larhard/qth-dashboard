/// City / port lists as a compact binary (web planner's table cache). Pure Dart.
///
/// The web planner parses the city TSVs on the page's only thread: the 169k
/// local towns took 2–3 s of every refresh (in time slices). A list parsed
/// once is stored column by column — every number column as a Float64
/// array, every text column as its values joined by `\n` in UTF-8 (one
/// native decode + split instead of a split and number parse per row), an
/// all-empty column as nothing — and [CityBinaryDecoder] rebuilds the same
/// [City] objects in the same order in a fraction of the time.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../models/city.dart';

/// Layout version of [encodeCityList]. Bump it when [City] gains or loses a
/// field or the TSV parse changes what it produces.
const cityBinaryFormatVersion = 1;

const _magic = 0x59544351; // "QCTY", little-endian

// Number columns, then text columns, in this order.
const _numCols = 6; // lat, lon, population, tidalRangeM, channelDepthM, maxVesselLengthM
const _textCols = 20;

/// Text columns whose values repeat a lot (the TSV parser interns them):
/// one String per distinct value after decoding too.
const _interned = <int>{1, 2, 3, 4, 5, 9, 10, 11, 12, 14, 15, 16, 17, 18, 19};

List<String> _texts(City c) => [
      c.name, c.country, c.timezone, c.portType, c.harbourSize, c.vhf, c.phone, c.callSign, //
      c.wpiIndex, c.facilities, c.harborType, c.harborUse, c.shelter, c.chart, c.navarea, //
      c.publication, c.publicationLink, c.pilotage, c.entryRestrictions, c.firstPortEntry,
    ];

/// [cities] as bytes (several parts, to be concatenated), or null when a
/// value can't be stored (a text with a line break — never in a TSV row).
List<Uint8List>? encodeCityList(List<City> cities) {
  final n = cities.length;
  final nums = Float64List(_numCols * n);
  final cols = List.generate(_textCols, (_) => <String>[]);
  final nonEmpty = List.filled(_textCols, false);
  for (var i = 0; i < n; i++) {
    final c = cities[i];
    nums[i] = c.lat;
    nums[n + i] = c.lon;
    nums[2 * n + i] = c.population.toDouble();
    nums[3 * n + i] = c.tidalRangeM;
    nums[4 * n + i] = c.channelDepthM;
    nums[5 * n + i] = c.maxVesselLengthM;
    final t = _texts(c);
    for (var k = 0; k < _textCols; k++) {
      final v = t[k];
      if (v.contains('\n')) return null;
      if (v.isNotEmpty) nonEmpty[k] = true;
      cols[k].add(v);
    }
  }
  final parts = <Uint8List>[];
  final h = ByteData(16)
    ..setUint32(0, _magic, Endian.little)
    ..setUint32(4, cityBinaryFormatVersion, Endian.little)
    ..setUint32(8, n, Endian.little)
    ..setUint32(12, _textCols, Endian.little);
  parts
    ..add(h.buffer.asUint8List())
    ..add(nums.buffer.asUint8List());
  final lens = ByteData(4 * _textCols);
  final blobs = <Uint8List>[];
  for (var k = 0; k < _textCols; k++) {
    final b = nonEmpty[k] ? utf8.encode(cols[k].join('\n')) : Uint8List(0);
    lens.setUint32(4 * k, b.length, Endian.little);
    blobs.add(b);
  }
  parts
    ..add(lens.buffer.asUint8List())
    ..addAll(blobs);
  return parts;
}

/// Rebuilds the list stored by [encodeCityList], resumably: [run] works
/// until done or until its `timeUp` says so (web: time slices). [ok] is
/// false when the bytes are not such a list (another version, truncated).
class CityBinaryDecoder {
  CityBinaryDecoder(Uint8List bin, {this.onCity}) {
    _ok = _open(bin);
  }

  /// Called for each rebuilt city, in order (e.g. to fill a grid).
  final void Function(City c)? onCity;

  /// The cities rebuilt so far, in the stored order.
  final List<City> cities = [];

  late final bool _ok;
  bool get ok => _ok;

  int _n = 0, _i = 0;
  Float64List _nums = Float64List(0);
  final List<List<String>?> _cols = List.filled(_textCols, null);

  bool _open(Uint8List bin) {
    if (bin.lengthInBytes < 16) return false;
    final h = ByteData.sublistView(bin, 0, 16);
    if (h.getUint32(0, Endian.little) != _magic ||
        h.getUint32(4, Endian.little) != cityBinaryFormatVersion ||
        h.getUint32(12, Endian.little) != _textCols) {
      return false;
    }
    final n = h.getUint32(8, Endian.little);
    final numBytes = 8 * _numCols * n;
    var at = 16 + numBytes;
    if (bin.lengthInBytes < at + 4 * _textCols) return false;
    final start = bin.offsetInBytes + 16;
    _nums = start % 8 == 0
        ? bin.buffer.asFloat64List(start, _numCols * n)
        : Float64List.sublistView(Uint8List.fromList(Uint8List.sublistView(bin, 16, 16 + numBytes)));
    final lens = ByteData.sublistView(bin, at, at + 4 * _textCols);
    at += 4 * _textCols;
    const decoder = Utf8Decoder(allowMalformed: true);
    for (var k = 0; k < _textCols; k++) {
      final len = lens.getUint32(4 * k, Endian.little);
      if (at + len > bin.lengthInBytes) return false;
      if (len > 0) {
        final vals = decoder.convert(bin, at, at + len).split('\n');
        if (vals.length != n) return false;
        if (_interned.contains(k)) {
          final pool = <String, String>{};
          for (var i = 0; i < n; i++) {
            final v = vals[i];
            if (v.isNotEmpty) vals[i] = pool[v] ??= v;
          }
        }
        _cols[k] = vals;
      } else if (n > 0 && k == 0) {
        return false; // every city has a name
      }
      at += len;
    }
    if (at != bin.lengthInBytes) return false;
    _n = n;
    return true;
  }

  /// Rebuilds cities until all are done (true) or until [timeUp] — asked
  /// every 256 cities — returns true (false: call again).
  bool run([bool Function()? timeUp]) {
    if (!_ok) return true;
    final n = _n, nums = _nums, cols = _cols;
    String t(int k, int i) => cols[k]?[i] ?? '';
    while (_i < n) {
      final i = _i++;
      final c = PortCity.of(
        name: t(0, i),
        country: t(1, i),
        lat: nums[i],
        lon: nums[n + i],
        population: nums[2 * n + i].toInt(),
        timezone: t(2, i),
        portType: t(3, i),
        harbourSize: t(4, i),
        vhf: t(5, i),
        phone: t(6, i),
        callSign: t(7, i),
        wpiIndex: t(8, i),
        facilities: t(9, i),
        harborType: t(10, i),
        harborUse: t(11, i),
        shelter: t(12, i),
        tidalRangeM: nums[3 * n + i],
        channelDepthM: nums[4 * n + i],
        maxVesselLengthM: nums[5 * n + i],
        chart: t(13, i),
        navarea: t(14, i),
        publication: t(15, i),
        publicationLink: t(16, i),
        pilotage: t(17, i),
        entryRestrictions: t(18, i),
        firstPortEntry: t(19, i),
      );
      cities.add(c);
      onCity?.call(c);
      if (timeUp != null && (i & 255) == 255 && timeUp()) return _i >= n;
    }
    return true;
  }
}

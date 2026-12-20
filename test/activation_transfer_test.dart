import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:qth_dashboard/models/activation_import.dart';
import 'package:qth_dashboard/models/poi_category.dart';
import 'package:qth_dashboard/refdata/ref_table.dart';
import 'package:qth_dashboard/services/activation_transfer.dart';
import 'package:qth_dashboard/services/reference_service.dart';

RefTable _table(List<String> refs) => RefTable.fromColumns(
      [for (final r in refs) '$r\tname\t50\t20\t0\t0\t0\t'],
      Float64List.fromList([for (final _ in refs) 50.0]),
      Float64List.fromList([for (final _ in refs) 20.0]),
    );

/// In-memory tables; records which were loaded / unloaded.
class _FakeTables implements RefTableLoader {
  _FakeTables(this.tables, {Set<PoiCategory> preloaded = const {}}) : loaded = {...preloaded};
  final Map<PoiCategory, RefTable> tables;
  final Set<PoiCategory> loaded;
  final loads = <PoiCategory>[];
  final unloads = <PoiCategory>[];

  @override
  bool isLoaded(PoiCategory c) => loaded.contains(c);

  @override
  Future<RefTable?> load(PoiCategory c) async {
    loads.add(c);
    final t = tables[c];
    if (t != null) loaded.add(c);
    return t;
  }

  @override
  void unload(PoiCategory c) {
    unloads.add(c);
    loaded.remove(c);
  }
}

String _qso(String sig, String info) =>
    '<QSO_DATE:8>20250501<MY_SIG:${sig.length}>$sig<MY_SIG_INFO:${info.length}>$info<EOR>\n';

void main() {
  final today = DateTime(2026, 1, 1);

  test('ADIF: refs match lower-case table codes (llota "llro-0156"), unknown ones are dropped', () async {
    final fake = _FakeTables({
      PoiCategory.llota: _table(['llro-0156', 'LLRO-0001', 'LlRo-0002']),
    });
    final scan = scanAdif(_qso('LLOTA', 'llro-0156, LLRO-0001, llro-0002, LLRO-9999'), today: today);
    final r = await checkImportAgainstTables(scan, tables: fake);
    expect(r.log.refsFor(PoiCategory.llota), {'LLRO-0156', 'LLRO-0001', 'LLRO-0002'});
    expect(r.unknownRefs, ['LLOTA LLRO-9999']);
  });

  test('ADIF: program without a reference list is imported unchecked, with a warning', () async {
    final fake = _FakeTables({PoiCategory.gma: _table(['GMA/1'])});
    final scan = scanAdif(_qso('GMA', 'GMA/1') + _qso('HEMA', 'HB/BE-001, HB/XX-999'), today: today);
    final r = await checkImportAgainstTables(scan, tables: fake);
    expect(r.log.refsFor(PoiCategory.hema), {'HB/BE-001', 'HB/XX-999'}); // not checked
    expect(r.log.refsFor(PoiCategory.gma), {'GMA/1'});
    expect(r.unknownRefs, isEmpty);
    expect(r.warnings.where((w) => w.startsWith('${PoiCategory.hema.tag}: no reference list')), hasLength(1));
    expect(r.warnings.where((w) => w.startsWith('${PoiCategory.gma.tag}:')), isEmpty);
  });

  test('ADIF: only tables loaded by the check are unloaded; untouched programs are not loaded', () async {
    final fake = _FakeTables({
      PoiCategory.gma: _table(['GMA/1']),
      PoiCategory.hema: _table(['HB/BE-001']),
      PoiCategory.wca: _table(['F-00001']),
    }, preloaded: {PoiCategory.hema, PoiCategory.wca});
    final scan = scanAdif(_qso('GMA', 'GMA/1') + _qso('HEMA', 'HB/BE-001'), today: today);
    await checkImportAgainstTables(scan, tables: fake);
    expect(fake.loads.toSet(), {PoiCategory.gma, PoiCategory.hema});
    expect(fake.unloads, [PoiCategory.gma]); // HEMA was on screen already → kept
    expect(fake.isLoaded(PoiCategory.hema), isTrue);
    expect(fake.isLoaded(PoiCategory.wca), isTrue);
  });
}

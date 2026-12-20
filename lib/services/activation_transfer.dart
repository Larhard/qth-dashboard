import '../models/activation_import.dart';
import '../models/poi_category.dart';
import 'reference_service.dart';

/// Stage 2 of an activation import against the installed reference tables
/// (web-safe: [ReferenceService] only). Loads each program's table that the
/// import touches, one at a time, looks up only the refs found (one pass over
/// the table, no per-row allocation), and frees the tables it loaded itself.
/// Programs without a reference list are imported unchecked (with a warning).
///
/// The match ignores ASCII letter case: imported refs are normalised to upper
/// case, while a few lists carry lower-case codes (llota.tsv: "llro-0156").
/// [tables] defaults to [ReferenceService.instance] (tests inject fakes).
Future<ActivationImportResult> checkImportAgainstTables(ActivationImportScan scan,
    {RefTableLoader? tables}) async {
  if (!scan.checkRefs) return finishActivationImport(scan);
  final rs = tables ?? ReferenceService.instance;
  final known = <PoiCategory, Set<String>>{};
  final unchecked = <PoiCategory>{};
  for (final c in PoiCategory.references) {
    final refs = scan.log.refsFor(c);
    if (refs.isEmpty) continue;
    final wasLoaded = rs.isLoaded(c);
    final t = await rs.load(c);
    if (t == null) {
      unchecked.add(c);
      continue;
    }
    known[c] = {for (final r in t.rowsWithRefsIgnoreCase(refs)) _asciiUpper(t.row(r).ref)};
    if (!wasLoaded) rs.unload(c);
  }
  return finishActivationImport(scan,
      knownRef: (c, ref) => known[c]?.contains(_asciiUpper(ref)) ?? false, unchecked: unchecked);
}

/// Upper case of ASCII letters only — the same fold as
/// [RefTable.rowsWithRefsIgnoreCase] (only called on the few matched refs).
String _asciiUpper(String s) =>
    String.fromCharCodes(s.codeUnits.map((c) => c >= 0x61 && c <= 0x7A ? c - 0x20 : c));

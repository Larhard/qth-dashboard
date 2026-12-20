import '../models/activation_import.dart';
import '../models/poi_category.dart';
import 'reference_service.dart';

/// Stage 2 of an activation import against the installed reference tables
/// (web-safe: [ReferenceService] only). Loads each program's table that the
/// import touches, one at a time, looks up only the refs found (one pass over
/// the table, no per-row allocation), and frees the tables it loaded itself.
/// Programs without a reference list are imported unchecked (with a warning).
Future<ActivationImportResult> checkImportAgainstTables(ActivationImportScan scan) async {
  if (!scan.checkRefs) return finishActivationImport(scan);
  final rs = ReferenceService.instance;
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
    known[c] = {for (final r in t.rowsWithRefs(refs)) t.row(r).ref};
    if (!wasLoaded) rs.unload(c);
  }
  return finishActivationImport(scan,
      knownRef: (c, ref) => known[c]?.contains(ref) ?? false, unchecked: unchecked);
}

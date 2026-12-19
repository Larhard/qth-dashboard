/// Downloaded reference-list storage for [ReferenceService], chosen per
/// platform at compile time:
///   • `ref_storage_io.dart`  — phone / desktop: `<app-support>/refs/<id>.tsv`;
///   • `ref_storage_web.dart` — web planner: no downloaded copies (bundled
///     assets only), so `dart:io` / path_provider stay out of the web build.
library;

export 'ref_storage_web.dart' if (dart.library.io) 'ref_storage_io.dart';

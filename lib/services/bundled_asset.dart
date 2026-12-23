import 'dart:typed_data';

/// A bundled reference table as [RefStorage] needs it: the category [id],
/// a [stamp] identifying the data (an extracted copy built from other data
/// is stale), and how to read the asset itself — called only when the copy
/// is missing or stale, because only the UI isolate can read assets.
typedef BundledAsset = ({String id, String stamp, Future<Uint8List> Function() bytes});

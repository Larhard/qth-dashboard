import 'package:flutter/painting.dart' show PaintingBinding;

import '../config/tuning.dart';

/// Applies [MemoryTuning]'s caps — both apps, right after the binding is up.
void applyMemoryCaps() {
  PaintingBinding.instance.imageCache
    ..maximumSizeBytes = MemoryTuning.imageCacheBytes
    ..maximumSize = MemoryTuning.imageCacheCount;
}

/// Non-web stand-in for the web planner's table cache: none. See
/// web_table_cache.dart.
library;

import 'ref_table_cache.dart';

abstract final class WebTableCache {
  /// Always null off the web: native tables parse in a background isolate.
  static RefTableCache? open() => null;
}

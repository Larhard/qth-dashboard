/// Web: the browser history's Back (see planner_history.dart).
library;

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:web/web.dart' as web;

VoidCallback? browserHistoryBack() => () => web.window.history.back();

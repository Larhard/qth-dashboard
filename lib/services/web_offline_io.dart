/// Non-web stand-in for the web planner's offline mode: none. See
/// web_offline.dart.
library;

import 'offline_bridge.dart';

/// Always null off the web (the phone app is offline by design).
OfflineBridge? webOfflineBridge() => null;

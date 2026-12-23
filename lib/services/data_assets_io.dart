/// Non-web data assets: the app bundle as is. See data_assets.dart.
library;

import 'package:flutter/services.dart' show AssetBundle, rootBundle;

/// Bundle for the big data assets (phone: APK assets, no extra cache).
AssetBundle get dataBundle => rootBundle;

/// SHA-256 (hex) of asset [key] in this build, when known — never off the web.
Future<String?> dataAssetSha(String key) async => null;

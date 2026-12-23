/// Settings → Offline maps → "Online map cache…" (phone) and the planner's
/// menu → "Map tile cache…" (web): the persistent tile cache's size cap
/// (Off / 50 … 2000 MB), usage per source and "Clear cache".
///
/// Web-safe: talks to the cache through [TileCacheAdmin] only
/// (`platformTileCacheAdmin()`). Phone: reading the usage opens the cache
/// worker only for the call (a few rows of the `sources` table, no scan);
/// changing the cap trims in the worker. Web: a few IndexedDB records.
library;

import 'package:flutter/material.dart';

import '../../config/tuning.dart';
import '../../theme/palette.dart';
import '../../widgets/keyboard_nav.dart';
import 'platform_tile_cache.dart';
import 'tile_cache_backend.dart';

/// Friendly name of a tile server host.
String tileSourceLabel(String host) {
  final h = host.toLowerCase();
  if (h.contains('openstreetmap')) return 'OpenStreetMap';
  if (h.contains('opentopomap')) return 'OpenTopoMap';
  if (h.contains('geoportal')) return 'Aerial photo (GUGiK)';
  return host;
}

String _mb(int bytes) {
  final mb = bytes / 1e6;
  return mb >= 10 || mb == 0 ? '${mb.round()} MB' : '${mb.toStringAsFixed(1)} MB';
}

String _capLabel(int mb) => mb == 0 ? 'Off' : '$mb MB';

/// One-line summary for the Settings tile.
String tileCacheSummary(TileCacheStats? s) {
  if (s == null) return 'Online map tiles you viewed are kept for offline use.';
  if (s.capBytes == 0) return 'Off — online map tiles are not kept.';
  return '${_mb(s.totalBytes)} of ${_mb(s.capBytes)} used · tiles you viewed, kept for offline use';
}

class OnlineTileCacheTile extends StatefulWidget {
  final bool dayMode;

  /// The cache (tests inject one in a temp directory).
  final TileCacheAdmin? cache;
  const OnlineTileCacheTile({super.key, required this.dayMode, this.cache});

  @override
  State<OnlineTileCacheTile> createState() => _OnlineTileCacheTileState();
}

class _OnlineTileCacheTileState extends State<OnlineTileCacheTile> {
  TileCacheStats? _stats;
  TileCacheAdmin? get _cache => widget.cache ?? platformTileCacheAdmin();
  Palette get _pal => Palette.of(widget.dayMode);

  @override
  void initState() {
    super.initState();
    _cache?.stats().then((s) {
      if (mounted) setState(() => _stats = s);
    });
  }

  Future<void> _open() async {
    final c = _cache;
    if (c == null) return;
    final s = await showTileCacheDialog(context, dayMode: widget.dayMode, cache: c, initial: _stats);
    if (s != null && mounted) setState(() => _stats = s);
  }

  @override
  Widget build(BuildContext context) => ListTile(
        key: const ValueKey('settingsTileCache'),
        leading: Icon(Icons.cached, color: _pal.textSecondary),
        title: Text('Online map cache…', style: TextStyle(color: _pal.textPrimary)),
        subtitle: Text(tileCacheSummary(_stats), style: TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35)),
        trailing: Icon(Icons.chevron_right, color: _pal.textDim),
        onTap: _open,
      );
}

/// Opens the cache dialog; returns the last stats (null when closed early).
/// [inBrowser]: the web planner's wording ("in this browser").
Future<TileCacheStats?> showTileCacheDialog(BuildContext context,
        {required bool dayMode, required TileCacheAdmin cache, TileCacheStats? initial, bool inBrowser = false}) =>
    showDialog<TileCacheStats>(
      context: context,
      builder: (_) => _TileCacheDialog(dayMode: dayMode, cache: cache, initial: initial, inBrowser: inBrowser),
    );

class _TileCacheDialog extends StatefulWidget {
  final bool dayMode;
  final TileCacheAdmin cache;
  final TileCacheStats? initial;
  final bool inBrowser;
  const _TileCacheDialog({required this.dayMode, required this.cache, this.initial, this.inBrowser = false});

  @override
  State<_TileCacheDialog> createState() => _TileCacheDialogState();
}

class _TileCacheDialogState extends State<_TileCacheDialog> {
  TileCacheStats? _s;
  bool _busy = false;
  Palette get _pal => Palette.of(widget.dayMode);

  @override
  void initState() {
    super.initState();
    _s = widget.initial;
    widget.cache.stats().then((s) {
      if (mounted && s != null) setState(() => _s = s);
    });
  }

  Future<bool> _confirm(String title, String body, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          backgroundColor: _pal.sheetBg,
          title: Text(title, style: TextStyle(color: _pal.textPrimary)),
          content: Text(body, style: TextStyle(color: _pal.textSecondary)),
          actions: [
            TextButton(
                autofocus: true,
                onPressed: () => Navigator.pop(d, false), child: Text('Cancel', style: TextStyle(color: _pal.textDim))),
            TextButton(
                onPressed: () => Navigator.pop(d, true), child: Text(action, style: TextStyle(color: _pal.textPrimary))),
          ],
        ),
      ) ==
      true;

  Future<void> _run(Future<TileCacheStats?> Function() op) async {
    setState(() => _busy = true);
    final s = await op();
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (s != null) _s = s;
    });
  }

  Future<void> _pick(int mb) async {
    final s = _s;
    final bytes = mb * 1000 * 1000;
    if (s != null && bytes == s.capBytes) return;
    if (s != null && s.totalBytes > bytes && s.totalBytes > 0) {
      final ok = await _confirm(
          mb == 0 ? 'Turn the cache off?' : 'Shrink the cache?',
          mb == 0
              ? 'Deletes all ${_mb(s.totalBytes)} of cached map tiles. Online maps then need a connection.'
              : 'Deletes the least recently used tiles, about ${_mb(s.totalBytes - (bytes * TileCacheTuning.trimToFraction).floor())}.',
          mb == 0 ? 'Turn off' : 'Shrink');
      if (!ok) return;
    }
    await _run(() => widget.cache.setCap(bytes));
  }

  Future<void> _clear() async {
    final s = _s;
    if (!await _confirm('Clear the map cache?',
        'Deletes ${s == null ? 'all' : _mb(s.totalBytes)} of cached online map tiles. They are downloaded again when viewed online.',
        'Clear')) {
      return;
    }
    await _run(widget.cache.clear);
  }

  @override
  Widget build(BuildContext context) {
    final s = _s;
    final capMb = s == null ? null : s.capBytes ~/ (1000 * 1000);
    final small = TextStyle(fontSize: 12, color: _pal.textDim, height: 1.35);
    // Keyboard (hardware keyboard / web planner): j k / Tab move between the
    // sizes, Enter / Space pick, c clears, Esc closes.
    return DialogKeys(
      autofocus: true,
      keys: {const KeyChord.char('c'): _busy || s == null || s.totalBytes == 0 ? null : _clear},
      child: AlertDialog(
      backgroundColor: _pal.sheetBg,
      scrollable: true,
      title: Text('Online map cache', style: TextStyle(color: _pal.textPrimary)),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(
            'Tiles of the online maps you view are kept ${widget.inBrowser ? 'in this browser' : 'on the phone'} '
            'and shown when there is no connection. When full, the tiles unused for the longest time are '
            'removed. Nothing is downloaded in advance.',
            style: small),
        const SizedBox(height: 8),
        for (final mb in TileCacheTuning.capChoicesMb)
          InkWell(
            key: ValueKey('tileCacheCap$mb'),
            onTap: _busy ? null : () => _pick(mb),
            child: Padding(
              // 20 px icon + 2 × 14: a full 48 dp touch row.
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Row(children: [
                Icon(capMb == mb ? Icons.radio_button_checked : Icons.radio_button_unchecked,
                    size: 20, color: capMb == mb ? _pal.textPrimary : _pal.textDim),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(_capLabel(mb) + (mb * 1000 * 1000 == TileCacheTuning.defaultCapBytes ? ' (default)' : ''),
                      style: TextStyle(color: _pal.textPrimary)),
                ),
              ]),
            ),
          ),
        const SizedBox(height: 8),
        if (s == null)
          Text('Usage unavailable.', style: small)
        else ...[
          Text('Used: ${_mb(s.totalBytes)}', style: TextStyle(color: _pal.textSecondary)),
          if (s.quotaLimitBytes case final int q)
            Text('Kept below ${_mb(q)}: half of the space the browser still allows this site.',
                key: const ValueKey('tileCacheQuota'), style: small),
          for (final e in s.sources.entries)
            Text('${tileSourceLabel(e.key)}: ${_mb(e.value.bytes)} · ${e.value.tiles} tiles', style: small),
        ],
        if (_busy) Padding(padding: const EdgeInsets.only(top: 8), child: LinearProgressIndicator(color: _pal.textDim, backgroundColor: _pal.divider)),
      ]),
      actions: [
        TextButton(
          key: const ValueKey('tileCacheClear'),
          onPressed: _busy || s == null || s.totalBytes == 0 ? null : _clear,
          child: keyLabel('c', 'Clear cache', dayMode: widget.dayMode, style: TextStyle(color: _pal.textSecondary)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _s),
          child: Text('Close', style: TextStyle(color: _pal.textPrimary)),
        ),
      ],
      ),
    );
  }
}

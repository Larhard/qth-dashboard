import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import '../services/anchor_service.dart';
import '../theme/palette.dart';

/// App-wide anchor alarm UI, mounted ONCE above the Navigator
/// (`MaterialApp.builder`), so it covers every route, dialog and sheet and
/// every dashboard state — including "waiting for GPS" — and is driven only by
/// the native anchor snapshot ([AnchorService.revision]), never by the
/// dashboard's own GPS.
///
///   • ALARM (un-muted)   → full-screen black↔red strobe + hold-to-mute.
///   • WARNING (un-muted) → a bottom banner with the reason + hold-to-mute. The
///                          app is inset above it (never covered): MOB and the
///                          anchor sheet's actions stay reachable.
///
/// Every acknowledgement is a deliberate 3-second hold:
///   • on the ALARM splash it LIFTS the anchor (user decision 2026-12-26: a full
///     alarm means check everything and drop again to re-arm — nothing may ring
///     again in the middle of that emergency);
///   • on the WARNING banner it mutes only the causes (and levels) shown while
///     the user held — warnings are transient; one that escalates to an alarm
///     rings. The hold restarts whenever what is shown changes.
///
/// The host itself polls the native snapshot once per second while an anchor is
/// active and the app is in the foreground (ONE periodic timer, only then), so
/// the alarm UI updates even when the dashboard is not rebuilding or disposed.
class AnchorAlarmHost extends StatefulWidget {
  final bool dayMode;
  final Widget child;

  const AnchorAlarmHost({super.key, required this.dayMode, required this.child});

  @override
  State<AnchorAlarmHost> createState() => _AnchorAlarmHostState();
}

class _AnchorAlarmHostState extends State<AnchorAlarmHost>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  /// Snapshot poll period while anchored (foreground only).
  static const pollEvery = Duration(seconds: 1);
  /// The deliberate hold that mutes.
  static const muteHold = Duration(seconds: 3);

  // Both run in real time: AnimationBehavior.preserve. With the default, a
  // phone set to "Remove animations" (some turn it on in battery saver) runs
  // every animation at 5 % of its length — the 3 s hold became ~150 ms, a tap
  // muted the alarm (field report 2026-12-26), and the strobe would flicker.
  // Strobe runs only while the alarm splash is shown — zero cost otherwise.
  late final AnimationController _strobe = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 700), animationBehavior: AnimationBehavior.preserve);
  late final AnimationController _mute =
      AnimationController(vsync: this, duration: muteHold, animationBehavior: AnimationBehavior.preserve)
        ..addStatusListener(_onMuteStatus);

  /// Time the finger has been down in the current hold (frame clock: real
  /// time on the phone, never scaled by the animation setting) — a mute also
  /// needs [muteHold] of it, whatever the animation did.
  late final Ticker _holdTicker = createTicker((e) => _heldFor = e);
  Duration _heldFor = Duration.zero;

  /// Sweep position when the current press began (a quick re-press resumes
  /// a partly reversed sweep: only the rest of the 3 s is then needed).
  double _holdFrom = 0;

  void _resetHeld() {
    if (_holdTicker.isActive) _holdTicker.stop();
    _heldFor = Duration.zero;
  }

  final _svc = AnchorService.instance;
  Timer? _poll;
  bool _resumed = true;
  // What the alarm UI showed when the current hold began (see shownKey).
  String? _holdKey;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final ls = WidgetsBinding.instance.lifecycleState;
    _resumed = ls == null || ls == AppLifecycleState.resumed;
    _svc.revision.addListener(_onAnchor);
    _mute.addListener(_onMuteProgress);
    _sync();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _svc.revision.removeListener(_onAnchor);
    _holdTicker.dispose();
    _strobe.dispose();
    _mute.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _resumed) return;
    _resumed = resumed;
    if (resumed && _svc.isActive) _svc.refresh(); // show a background alarm at once
    _syncPoll();
  }

  /// One periodic timer, only while anchored AND in the foreground.
  void _syncPoll() {
    final want = _svc.isActive && _resumed;
    if (want && _poll == null) {
      _poll = Timer.periodic(pollEvery, (_) => _svc.refresh());
    } else if (!want && _poll != null) {
      _poll!.cancel();
      _poll = null;
    }
  }

  /// The current hold began on the ALARM splash (it then lifts the anchor).
  bool _holdOnAlarm = false;

  void _onMuteProgress() {
    // Remember what was on screen when the hold started.
    if (_mute.value > 0 && _holdKey == null) {
      _holdKey = _svc.shownKey;
      _holdOnAlarm = _alarm;
    }
    if (_mute.value == 0) _holdKey = null;
    // The real-time clock of the hold: runs while the sweep moves forward.
    if (_mute.status == AnimationStatus.forward) {
      if (!_holdTicker.isActive) {
        _holdFrom = _mute.value;
        _holdTicker.start();
      }
    } else if (_mute.status != AnimationStatus.completed) {
      _resetHeld();
    }
  }

  void _onMuteStatus(AnimationStatus s) {
    if (s == AnimationStatus.reverse || s == AnimationStatus.dismissed) _resetHeld();
    if (s != AnimationStatus.completed) return;
    // The real time held must match the sweep made — never shorter.
    final heldLongEnough =
        _heldFor >= muteHold * (1 - _holdFrom) - const Duration(milliseconds: 100);
    final sameAsShown = _holdKey == null || _holdKey == _svc.shownKey;
    _mute.reset();
    _holdKey = null;
    _resetHeld();
    if (!heldLongEnough) return; // never shorter than the deliberate hold
    if (_holdOnAlarm && _alarm) {
      // A full alarm acknowledged = the anchor lifted (re-drop to re-arm).
      _svc.liftFromAlarm();
      return;
    }
    if (!sameAsShown || _alarm) return; // changed under the finger (e.g. now an alarm): hold again
    _svc.mute(shownLevels: _svc.shownLevels, shownState: _svc.level.index);
  }

  bool get _alarm => _svc.isActive && _svc.level == AnchorAlarmLevel.alarm;
  bool get _warning => _svc.isActive && _svc.level == AnchorAlarmLevel.warning;

  void _sync() {
    _syncPoll();
    // The shown level / causes changed during a hold: restart it, so a hold
    // only ever mutes what the user was looking at.
    if (_holdKey != null && _holdKey != _svc.shownKey && _mute.value != 0) {
      _mute.stop();
      _mute.value = 0;
      _holdKey = null;
    }
    if (_alarm) {
      if (!_strobe.isAnimating) _strobe.repeat(reverse: true);
    } else {
      if (_strobe.isAnimating) _strobe.stop();
    }
    if (!_alarm && !_warning && _mute.value != 0) _mute.reset(); // cancel a partial hold
  }

  void _onAnchor() {
    if (!mounted) return;
    setState(_sync);
  }

  @override
  Widget build(BuildContext context) {
    // The tree shape never changes with the level (the app's Navigator below
    // must keep its routes): only the banner is added / removed after it.
    return Stack(
      textDirection: TextDirection.ltr,
      fit: StackFit.expand,
      children: [
        Column(
          children: [
            // While the WARNING banner shows, the whole app (dashboard, routes,
            // sheets, dialogs) is laid out in the space ABOVE it — the banner
            // never covers MOB or the anchor sheet's actions (safety).
            Expanded(
              child: LayoutBuilder(builder: (context, c) {
                final mq = MediaQuery.of(context);
                final covered = c.hasBoundedHeight ? math.max(0.0, mq.size.height - c.maxHeight) : 0.0;
                return MediaQuery(
                  data: covered == 0
                      ? mq
                      : mq.copyWith(
                          size: Size(c.maxWidth, c.maxHeight),
                          // The banner owns the bottom system inset now.
                          padding: mq.padding.copyWith(bottom: 0),
                          viewPadding: mq.viewPadding.copyWith(bottom: 0),
                          viewInsets: mq.viewInsets
                              .copyWith(bottom: math.max(0.0, mq.viewInsets.bottom - covered)),
                        ),
                  child: widget.child,
                );
              }),
            ),
            if (_warning && !_alarm) AnchorWarningBanner(dayMode: widget.dayMode, muteController: _mute),
          ],
        ),
        if (_alarm)
          AnchorAlarmOverlay(dayMode: widget.dayMode, strobe: _strobe, muteController: _mute),
      ],
    );
  }
}

/// Full-screen anchor-alarm splash: a black↔red strobe with the alarm reasons
/// and a hold-to-mute control.
class AnchorAlarmOverlay extends StatelessWidget {
  final bool dayMode;

  /// Drives the black↔red blink (read-only here).
  final Animation<double> strobe;

  /// Hold-to-mute progress; driven forward while the user presses and reversed on
  /// release. A full sweep (its status listener, owned by the parent) mutes.
  final AnimationController muteController;

  const AnchorAlarmOverlay({
    super.key,
    required this.dayMode,
    required this.strobe,
    required this.muteController,
  });

  /// The alarm reason lines (also used by tests): the ringing causes, or a
  /// latch note when the cause has already cleared.
  static List<String> reasonLines(AnchorService svc) {
    final r = svc.reasons();
    return r.isNotEmpty ? r : ['Alarm latched — the cause has cleared'];
  }

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    return Positioned.fill(
      child: Material(
        type: MaterialType.transparency,
        child: AnimatedBuilder(
          animation: strobe,
          builder: (_, __) {
            final bright = strobe.value > 0.5;
            // Night: black ↔ kN4 with kN0 text — never a full-screen kN0 fill.
            final fg = pal.alarmFg(bright);
            final bg = pal.alarmBg(bright);
            final svc = AnchorService.instance;
            final muted = svc.reasons(muted: true);
            return Container(
              key: const ValueKey('anchorAlarmOverlay'),
              color: bg,
              child: SafeArea(
                child: Center(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.anchor, size: 72, color: fg),
                        const SizedBox(height: 16),
                        Text('ANCHOR ALARM',
                            style: TextStyle(
                              fontSize: 32,
                              fontWeight: FontWeight.w900,
                              color: fg,
                              letterSpacing: 4,
                            )),
                        const SizedBox(height: 8),
                        for (final line in reasonLines(svc))
                          Text(line,
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 18, color: fg)),
                        if (muted.isNotEmpty)
                          Text('Muted: ${muted.join(' · ')}',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 13, color: fg)),
                        if (!svc.soundOk)
                          Text('The siren could not start — check the phone',
                              key: const ValueKey('anchorSirenFailed'),
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: fg)),
                        const SizedBox(height: 48),
                        // Acknowledge = lift — must HOLD for 3 s (a tap won't).
                        MuteHoldButton(controller: muteController, color: fg, action: 'LIFT ANCHOR'),
                        const SizedBox(height: 16),
                        Text('Holding lifts the anchor: the watch stops. Check everything, '
                            'then drop the anchor again (Menu → Anchor) to re-arm.',
                            key: const ValueKey('anchorAlarmHint'),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: 12,
                                color: pal.alarmHint(bright))),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Bottom banner for an un-muted WARNING: the reasons + hold-to-mute. It is laid
/// out BELOW the app ([AnchorAlarmHost] insets the app above it), so nothing —
/// MOB, the anchor sheet's Lift / Re-drop / Change radius — is ever covered
/// (no strobe — a warning is a nudge, not a siren). Kept compact for short
/// landscape screens.
class AnchorWarningBanner extends StatelessWidget {
  final bool dayMode;
  final AnimationController muteController;

  const AnchorWarningBanner({super.key, required this.dayMode, required this.muteController});

  @override
  Widget build(BuildContext context) {
    final pal = Palette.of(dayMode);
    final svc = AnchorService.instance;
    final c = pal.stale;
    return Material(
      key: const ValueKey('anchorWarningBanner'),
      color: pal.sheetBg,
      shape: Border(top: BorderSide(color: c, width: 2)),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
          child: Row(children: [
            Icon(Icons.anchor, color: c, size: 24),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('ANCHOR WARNING',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w800, letterSpacing: 1.5, color: c)),
                  for (final line in svc.reasons())
                    Text(line,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, color: pal.textPrimary)),
                ],
              ),
            ),
            const SizedBox(width: 8),
            MuteHoldButton(controller: muteController, color: c, compact: true),
          ]),
        ),
      ),
    );
  }
}

/// Hold-to-acknowledge control with a MOB-style progress bar. A tap does
/// nothing; the owner's status listener acts after a continuous 3-second hold
/// ([action]: MUTE on the warning banner, LIFT ANCHOR on the alarm splash).
class MuteHoldButton extends StatelessWidget {
  final AnimationController controller;
  final Color color;
  final bool compact;
  final String action;

  const MuteHoldButton(
      {super.key, required this.controller, required this.color, this.compact = false, this.action = 'MUTE'});

  @override
  Widget build(BuildContext context) {
    return Listener(
      key: const ValueKey('anchorMuteHold'),
      onPointerDown: (_) => controller.forward(from: controller.value),
      onPointerUp: (_) => controller.reverse(),
      onPointerCancel: (_) => controller.reverse(),
      behavior: HitTestBehavior.opaque,
      child: AnimatedBuilder(
        animation: controller,
        builder: (_, __) => Container(
          width: compact ? 120 : 240,
          constraints: BoxConstraints(minHeight: compact ? 48 : 0),
          padding: compact
              ? const EdgeInsets.symmetric(horizontal: 8, vertical: 8)
              : const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
          decoration: BoxDecoration(
            border: Border.all(color: color, width: 2),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                  controller.value > 0
                      ? 'KEEP HOLDING…'
                      : (compact ? 'HOLD 3s\nTO $action' : 'HOLD 3s TO $action'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                      fontSize: compact ? 12 : 16,
                      fontWeight: FontWeight.w800,
                      letterSpacing: compact ? 1 : 2,
                      color: color)),
              SizedBox(height: compact ? 6 : 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  value: controller.value,
                  minHeight: 6,
                  backgroundColor: color.withValues(alpha: 0.20),
                  valueColor: AlwaysStoppedAnimation<Color>(color),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

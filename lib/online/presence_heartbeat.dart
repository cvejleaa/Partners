import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'online_service.dart';

/// True når appen er synlig/i forgrunden.
bool appVisible() {
  final AppLifecycleState? s = WidgetsBinding.instance.lifecycleState;
  return s != AppLifecycleState.hidden && s != AppLifecycleState.paused;
}

/// Tilstedeværelses-stemplet for ét spil — delt af lobbyen og spilskærmen, så
/// de to ikke kan drive fra hinanden (#99: lobbyen manglede synligheds-tjekket).
///
/// Stempler KUN når appen er synlig: en fraværende spiller (fx en Android-PWA
/// i baggrunden) skal se "væk" ud og have sin push. Stopper for altid, når
/// spillet er slettet eller slut ([end], #109) — ellers skriver en glemt fane
/// 300 gange i timen på et spil, der ikke findes.
class PresenceHeartbeat {
  PresenceHeartbeat({
    required this.beat,
    this.onTick,
    this.isVisible = appVisible,
  });

  final void Function() beat;

  /// Kaldes ved HVERT tik, også når der ikke stemples.
  final void Function()? onTick;
  final bool Function() isVisible;

  Timer? _timer;
  bool _ended = false;

  void start() {
    beatNow();
    _timer ??= Timer.periodic(kPresenceInterval, (_) {
      beatNow();
      onTick?.call();
    });
  }

  void beatNow() {
    if (_ended || !isVisible()) return;
    beat();
  }

  void end() => _ended = true;

  void dispose() {
    end();
    _timer?.cancel();
  }
}

/// Hvilke pladser vises som "online"? Siger kun til, når SVARET er et andet end
/// sidst (#97): før byggede hvert presence-snapshot hele spilskærmen om, ca.
/// hvert 4. sekund, selv om ingen var kommet eller gået.
///
/// "Væk" indtræder ved at tiden går, ikke ved et snapshot — derfor skal
/// [update] også kaldes fra en timer, ikke kun fra presence-lytteren.
class OnlineSeatsTracker {
  Set<int> seats = const <int>{};

  bool update(List<dynamic> uids, Map<String, int> presenceMs) {
    final Set<int> next = <int>{
      for (int seat = 0; seat < uids.length; seat++)
        if (!OnlineService.seatIsAway(uids, presenceMs, seat)) seat,
    };
    if (setEquals(next, seats)) return false;
    seats = next;
    return true;
  }
}

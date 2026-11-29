/// Server-synchronized clock for expiry and message timestamps.
///
/// Before the first server sample, the device clock is used as a fallback.
/// After synchronization, time advances from the last server timestamp using
/// a monotonic elapsed-time source, so wall-clock changes cannot move expiry
/// timers forwards or backwards.
class ServerClock {
  ServerClock({
    DateTime Function()? localNow,
    Duration Function()? monotonicNow,
  })  : _localNow = localNow ?? DateTime.now,
        _monotonicNow = monotonicNow;

  final DateTime Function() _localNow;
  final Duration Function()? _monotonicNow;
  final Stopwatch _stopwatch = Stopwatch();

  DateTime? _serverAnchorUtc;
  Duration? _monotonicAnchor;
  bool _hasSample = false;

  Duration get _elapsed => _monotonicNow?.call() ?? _stopwatch.elapsed;

  DateTime nowUtc() {
    if (!_hasSample) return _localNow().toUtc();

    final serverAnchor = _serverAnchorUtc!;
    final monotonicAnchor = _monotonicAnchor!;
    return serverAnchor.add(_elapsed - monotonicAnchor);
  }

  DateTime now() => nowUtc().toLocal();

  /// Adopts a server timestamp without allowing delayed responses to move
  /// an already-synchronized clock backwards.
  void observe(DateTime serverNow) {
    final sampleUtc = serverNow.toUtc();
    if (_hasSample && sampleUtc.isBefore(nowUtc())) return;

    _serverAnchorUtc = sampleUtc;
    _monotonicAnchor = _elapsed;
    _hasSample = true;
    if (!_stopwatch.isRunning && _monotonicNow == null) {
      _stopwatch.start();
    }
  }

  /// Clears the server sample. The device clock is used until the next sample.
  void reset() {
    _serverAnchorUtc = null;
    _monotonicAnchor = null;
    _hasSample = false;
  }

  bool get hasSample => _hasSample;
}

/// Shared clock used by the app UI and models.
final ServerClock serverClock = ServerClock();

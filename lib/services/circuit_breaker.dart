/// Small time-based circuit breaker for a failing provider.
///
/// Opens after [recordFailure] for [pause], then closes again automatically.
class CircuitBreaker {
  CircuitBreaker({required this.pause, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final Duration pause;
  final DateTime Function() _clock;
  DateTime? _openUntil;

  bool get isOpen {
    final until = _openUntil;
    return until != null && _clock().isBefore(until);
  }

  void recordFailure() => _openUntil = _clock().add(pause);

  void reset() => _openUntil = null;
}

import 'package:flutter_test/flutter_test.dart';
import 'package:music/services/circuit_breaker.dart';

void main() {
  test('breaker opens for the pause window and closes again', () {
    var now = DateTime(2026, 1, 1, 12);
    final breaker = CircuitBreaker(
      pause: const Duration(minutes: 2),
      clock: () => now,
    );

    expect(breaker.isOpen, isFalse);
    breaker.recordFailure();
    expect(breaker.isOpen, isTrue);

    now = now.add(const Duration(minutes: 1, seconds: 59));
    expect(breaker.isOpen, isTrue);
    now = now.add(const Duration(seconds: 1));
    expect(breaker.isOpen, isFalse);
  });

  test('reset closes the breaker immediately', () {
    final breaker = CircuitBreaker(pause: const Duration(minutes: 5));
    breaker.recordFailure();
    expect(breaker.isOpen, isTrue);
    breaker.reset();
    expect(breaker.isOpen, isFalse);
  });
}

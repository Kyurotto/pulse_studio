import 'dart:math';
import 'package:material_ui/material_ui.dart';
import '../services/app_route_observer.dart';
import '../theme/app_theme.dart';

class AnimatedVisualizer extends StatefulWidget {
  final bool isPlaying;
  final int barCount;
  final double maxHeight;
  final double barWidth;
  final List<Color>? gradientColors;
  final List<double>? equalizerBands;
  final bool reduceAnimations;

  const AnimatedVisualizer({
    super.key,
    required this.isPlaying,
    this.barCount = 18,
    this.maxHeight = 48,
    this.barWidth = 3.5,
    this.gradientColors,
    this.equalizerBands,
    this.reduceAnimations = false,
  });

  @override
  State<AnimatedVisualizer> createState() => _AnimatedVisualizerState();
}

class _AnimatedVisualizerState extends State<AnimatedVisualizer>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver, RouteAware {
  late AnimationController _controller;
  final List<double> _randomFactors = [];
  final Random _random = Random(42);

  /// False while a pushed page covers this widget, or while the app is in the
  /// background. The controller keeps running otherwise, which burns a frame
  /// callback per visible frame for nothing.
  bool _routeVisible = true;
  bool _appResumed = true;
  PageRoute<dynamic>? _subscribedRoute;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _appResumed = WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    for (int i = 0; i < widget.barCount; i++) {
      _randomFactors.add(0.3 + _random.nextDouble() * 0.7);
    }
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    );
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute<dynamic> && !identical(route, _subscribedRoute)) {
      if (_subscribedRoute != null) {
        appRouteObserver.unsubscribe(this);
      }
      _subscribedRoute = route;
      appRouteObserver.subscribe(this, route);
    }
    _syncTicker();
  }

  @override
  void didUpdateWidget(AnimatedVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isPlaying != oldWidget.isPlaying ||
        widget.reduceAnimations != oldWidget.reduceAnimations) {
      _syncTicker();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed != _appResumed) {
      _appResumed = resumed;
      _syncTicker();
    }
  }

  @override
  void didPushNext() {
    _routeVisible = false;
    _syncTicker();
  }

  @override
  void didPopNext() {
    _routeVisible = true;
    _syncTicker();
  }

  void _syncTicker() {
    final shouldAnimate = widget.isPlaying &&
        !widget.reduceAnimations &&
        _routeVisible &&
        _appResumed;
    if (shouldAnimate) {
      if (!_controller.isAnimating) {
        _controller.repeat();
      }
    } else if (_controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_subscribedRoute != null) {
      appRouteObserver.unsubscribe(this);
    }
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = widget.gradientColors ?? [AppTheme.primary, AppTheme.secondary];

    return ExcludeSemantics(
      child: AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        return FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.bottomCenter,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: List.generate(widget.barCount, (index) {
              double value;
              if (widget.isPlaying) {
                if (widget.reduceAnimations) {
                  value = 0.42 * _randomFactors[index % _randomFactors.length];
                } else {
                  final phase = (index / widget.barCount) * 2 * pi;
                  final t = _controller.value * 2 * pi;
                  final wave1 = sin(t * 1.5 + phase);
                  final wave2 = cos(t * 2.2 + phase * 1.8);
                  value = ((wave1 + wave2) / 2).abs() * _randomFactors[index % _randomFactors.length];
                }

                final bands = widget.equalizerBands;
                if (bands != null && bands.isNotEmpty) {
                  final bandIndex = ((index / widget.barCount) * bands.length).clamp(0, bands.length - 1).toInt();
                  final boost = 1.0 + (bands[bandIndex] / 20.0);
                  value = value * boost;
                }
                value = value.clamp(0.15, 1.0);
              } else {
                value = 0.12;
              }

              final height = (value * widget.maxHeight).clamp(4.0, widget.maxHeight);

              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 1.5),
                child: Container(
                  width: widget.barWidth,
                  height: height,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(4),
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: colors,
                    ),
                    boxShadow: widget.isPlaying
                        ? [
                            BoxShadow(
                              color: colors.first.withValues(alpha: 0.4),
                              blurRadius: 4,
                              offset: const Offset(0, -2),
                            ),
                          ]
                        : null,
                  ),
                ),
              );
            }),
          ),
        );
      },
    ));
  }
}

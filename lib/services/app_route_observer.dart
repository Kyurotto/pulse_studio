import 'package:material_ui/material_ui.dart';

/// Route observer shared with [MaterialApp] so widgets can pause work when a
/// full-screen route is pushed over them. The dashboard stays mounted under
/// pushed pages, so without this its animations keep ticking off-screen.
final RouteObserver<PageRoute<dynamic>> appRouteObserver =
    RouteObserver<PageRoute<dynamic>>();

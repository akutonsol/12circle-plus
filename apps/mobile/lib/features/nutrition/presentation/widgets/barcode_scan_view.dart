import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../../../core/observability/app_failure.dart';
import '../../../workout/presentation/widgets/section_load_failure.dart';
import '../../data/nutrition_service.dart';

/// Hands on a product found. Answer `false` when it was NOT taken (the parent
/// ignores it, e.g. while a meal is still being saved): the scanner then drops
/// its spinner and scans again after its usual pause (Mission 18, R6-F3).
/// Any other answer (or none) means taken: the parent replaces this view.
/// An answer given as a Future is awaited first (Mission 19, L-4).
typedef BarcodeFoundCallback = Object? Function(Map<String, dynamic> food);

class BarcodeScanView extends StatefulWidget {
  final BarcodeFoundCallback onFound;
  const BarcodeScanView({super.key, required this.onFound});

  @override
  State<BarcodeScanView> createState() => _BarcodeScanViewState();
}

class _BarcodeScanViewState extends State<BarcodeScanView> {
  final _ctrl = MobileScannerController();
  bool _processing = false;
  // Post-review F2: the spinner is shown only while a lookup runs (a failure
  // keeps [_processing] for its pause, with its message and no spinner).
  bool _lookingUp = false;
  // Post-review F1: which lookup is the latest, so an earlier one's pause
  // does not end a later one's.
  int _attempt = 0;
  String? _statusMessage;

  late final AppLifecycleListener _lifecycle;
  // M19 review F-1: set when the app goes to the background (Settings).
  bool _wasHidden = false;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onScannerState);
    _lifecycle = AppLifecycleListener(
        onHide: () => _wasHidden = true, onResume: _retryIfDenied);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _ctrl.removeListener(_onScannerState);
    _ctrl.dispose();
    super.dispose();
  }

  /// M19 · R-4: the denied message says to allow access in Settings and try
  /// again. Granting it on Android does not restart the app, and
  /// mobile_scanner does not watch the lifecycle when it is given a
  /// controller (this view gives one), so nothing tried again until the
  /// scanner was reopened. Back from the background with access denied, the
  /// camera is started again (a failure stays in its state).
  ///
  /// Review F-1: only after a trip to the background. The permission dialog
  /// itself takes the app to inactive and back (never hidden), and `start`
  /// while denied shows that dialog, so retrying on every resume asked again
  /// the moment the member tapped Deny.
  void _retryIfDenied() {
    final cameBack = _wasHidden;
    _wasHidden = false;
    if (!cameBack) return;
    if (_ctrl.value.error?.errorCode !=
        MobileScannerErrorCode.permissionDenied) {
      return;
    }
    unawaited(_ctrl.start().catchError((Object e, StackTrace st) {
      reportError('nutrition.barcode.camera', e, st);
    }));
  }

  /// M19 · NP-6: a camera that would not start is reported (each start that
  /// fails is a new error; rebuilds do not report) — unless access was
  /// declined: a member's choice, not a fault.
  void _onScannerState() {
    final error = _ctrl.value.error;
    if (error == null) return;
    if (error.errorCode == MobileScannerErrorCode.permissionDenied) return;
    reportError('nutrition.barcode.camera', error, StackTrace.current);
  }

  /// M19 · NP-6: what the member is told when the camera would not start
  /// (it was mobile_scanner's own box: in a release build "An unexpected
  /// error occurred.", under "Point camera at a food barcode"). Denied access
  /// gets the AI scan's words (ai_scan_view.dart).
  static String _cameraMessage(MobileScannerException error) =>
      error.errorCode == MobileScannerErrorCode.permissionDenied
          ? "Couldn't open your camera — allow camera access in Settings, "
              'then try again.'
          : couldntMessage('open your camera', error);

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_processing) return;
    final barcode = capture.barcodes.firstOrNull;
    final rawValue = barcode?.rawValue;
    if (rawValue == null) return;

    final attempt = ++_attempt;
    setState(() {
      _processing = true;
      _lookingUp = true;
      _statusMessage = 'Looking up barcode…';
    });

    // Local foods table → OpenFoodFacts fallback.
    // M17 · NUT-1: a lookup that failed is not "not found" (it was: the
    // lookup swallowed every failure). The failure is recorded by the lookup.
    Map<String, dynamic>? result;
    Object? failure;
    try {
      result = await NutritionService().lookupBarcode(rawValue);
    } catch (e) {
      failure = e;
    }

    if (!mounted) return;

    if (result != null) {
      // M19 · L-4: a parent may answer later (a Future); its answer counts.
      // M19 · R-3: a parent's failure escaped the barcode stream uncaught and
      // left the spinner for ever; it is recorded and read as "not taken".
      Object? taken;
      try {
        final answer = widget.onFound(result);
        taken = answer is Future ? await answer : answer;
      } catch (e, st) {
        reportError('nutrition.barcode.onFound', e, st);
        taken = false;
      }
      if (!mounted) return;
      if (taken != false) return; // taken: the view goes
      // Not taken: nothing will replace this view, so it must not wait for
      // ever. The usual prompt is back, and the barcode still in view is not
      // looked up again until the same 2 s pause a "not found" gets.
      setState(() {
        _lookingUp = false;
        _statusMessage = null;
      });
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && attempt == _attempt) setState(() => _processing = false);
      });
    } else {
      setState(() {
        _statusMessage = failure == null
            ? 'Barcode $rawValue not found. Try the AI scan or search.'
            : "Couldn't look up barcode $rawValue. "
                '${foodDatabaseUnreachable(failure) ? 'Check your connection and try again.' : 'Try again in a moment.'}';
        // After a failure the barcode still in view is not looked up (and
        // reported) again until the message has shown (final review R2-F6).
        // "Not found" scans again at once, as before.
        _processing = failure != null;
        _lookingUp = false;
      });
      // Resume scanning after 2s — unless a later lookup has started since
      // (after "not found"); its own pause ends it (post-review F1).
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && attempt == _attempt) {
          setState(() {
            _statusMessage = null;
            _processing = false;
          });
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        MobileScanner(
          controller: _ctrl,
          onDetect: _onDetect,
          // The words are in the pill below; the box stays empty.
          errorBuilder: (_, __, ___) => const ColoredBox(color: Colors.black),
        ),

        // Scanning overlay
        Center(
          child: Container(
            width: 260,
            height: 130,
            decoration: BoxDecoration(
              border: Border.all(color: const Color(0xFFA855F7), width: 2.5),
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        ),

        // Corner brackets
        ..._corners(),

        // Status / instructions
        Positioned(
          bottom: 40,
          left: 0, right: 0,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(30),
              ),
              child: ValueListenableBuilder<MobileScannerState>(
                valueListenable: _ctrl,
                builder: (_, state, __) => Text(
                _statusMessage ??
                    switch (state.error) {
                      final error? => _cameraMessage(error),
                      null => 'Point camera at a food barcode',
                    },
                style: const TextStyle(color: Colors.white, fontSize: 13,
                  fontWeight: FontWeight.w500),
                textAlign: TextAlign.center,
              )),
            ),
          ),
        ),

        if (_lookingUp)
          const Center(child: CircularProgressIndicator(color: Color(0xFFA855F7))),
      ],
    );
  }

  List<Widget> _corners() {
    const sz = 24.0;
    const thick = 3.0;
    const clr = Color(0xFFA855F7);
    const cy = 65.0;
    return [
      // top-left
      Positioned(
        left: (MediaQuery.of(context).size.width - 260) / 2,
        top: (MediaQuery.of(context).size.height / 2) - cy,
        child: _Corner(top: true, left: true, size: sz, thick: thick, color: clr)),
      // top-right
      Positioned(
        right: (MediaQuery.of(context).size.width - 260) / 2,
        top: (MediaQuery.of(context).size.height / 2) - cy,
        child: _Corner(top: true, left: false, size: sz, thick: thick, color: clr)),
      // bottom-left
      Positioned(
        left: (MediaQuery.of(context).size.width - 260) / 2,
        top: (MediaQuery.of(context).size.height / 2) + cy - sz,
        child: _Corner(top: false, left: true, size: sz, thick: thick, color: clr)),
      // bottom-right
      Positioned(
        right: (MediaQuery.of(context).size.width - 260) / 2,
        top: (MediaQuery.of(context).size.height / 2) + cy - sz,
        child: _Corner(top: false, left: false, size: sz, thick: thick, color: clr)),
    ];
  }
}

class _Corner extends StatelessWidget {
  final bool top, left;
  final double size, thick;
  final Color color;
  const _Corner({required this.top, required this.left,
    required this.size, required this.thick, required this.color});

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size, height: size,
    child: CustomPaint(painter: _CornerPainter(top, left, thick, color)),
  );
}

class _CornerPainter extends CustomPainter {
  final bool top, left;
  final double thick;
  final Color color;
  const _CornerPainter(this.top, this.left, this.thick, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color..strokeWidth = thick
        ..style = PaintingStyle.stroke..strokeCap = StrokeCap.round;
    final x = left ? 0.0 : size.width;
    final y = top ? 0.0 : size.height;
    final ex = left ? size.width : 0.0;
    final ey = top ? size.height : 0.0;
    canvas.drawLine(Offset(x, y), Offset(ex, y), paint);
    canvas.drawLine(Offset(x, y), Offset(x, ey), paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

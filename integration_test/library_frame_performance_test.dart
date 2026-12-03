// Run only on an explicitly authorized disposable device, in profile mode.
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support/frame_summary.dart';
import 'support/library_workload.dart';

class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Network disabled for synthetic UI performance test');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('BLACKOUT_PERFORMANCE_LAB');
  testWidgets('profile synthetic library search and scroll', (tester) async {
    expect(kProfileMode, isTrue, reason: 'Debug/JIT frames are not acceptance evidence');
    final workload = SyntheticLibraryWorkload();
    final previousHttp = HttpOverrides.current;
    HttpOverrides.global = _OfflineHttp();
    try {
      await workload.initialize();
      await workload.mount(tester);
      await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
      final samples = <FrameTiming>[];
      void collect(List<FrameTiming> frames) => samples.addAll(frames);
      binding.addTimingsCallback(collect);
      try {
        await workload.exercise(tester);
        await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
      } finally {
        binding.removeTimingsCallback(collect);
      }
      expect(tester.takeException(), isNull);
      binding.reportData ??= <String, dynamic>{};
      binding.reportData!['blackout_library_frames'] = {
        'scope': 'profile-mode synthetic library; no VPN or production data',
        'profiles': SyntheticLibraryWorkload.profileCount,
        'search_changes': SyntheticLibraryWorkload.searchChanges,
        'scroll_drags': SyntheticLibraryWorkload.scrollDrags,
        'profile_mode': kProfileMode,
        'budget_reference_us': 16667,
        'build': summarizeFrameMicros(samples.map((f) => f.buildDuration.inMicroseconds).toList()),
        'raster': summarizeFrameMicros(samples.map((f) => f.rasterDuration.inMicroseconds).toList()),
        'total_span': summarizeFrameMicros(samples.map((f) => f.totalSpan.inMicroseconds).toList()),
      };
    } finally {
      try {
        await tester.pumpWidget(const SizedBox.shrink());
        await workload.close();
      } finally {
        HttpOverrides.global = previousHttp;
      }
    }
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 3)));
}

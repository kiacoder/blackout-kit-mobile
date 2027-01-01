import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../integration_test/support/library_workload.dart';

void main() {
  late SyntheticLibraryWorkload workload;
  setUp(() async {
    workload = SyntheticLibraryWorkload();
    await workload.initialize();
  });
  tearDown(() async => workload.close());

  testWidgets('synthetic profile workload performs all search and scroll changes',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(393, 852));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await workload.mount(tester);
    await workload.exercise(tester);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

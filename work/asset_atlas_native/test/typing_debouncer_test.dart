import 'package:asset_atlas_native/main.dart';
import 'package:flutter_test/flutter_test.dart';

/// Filtering waits for the typist, not the other way round.
///
/// A filter pass carrying a query costs 485 ms over the 480,826-asset
/// catalog, and the collapse after it 198 ms with keys warm (measured by
/// `test/select_and_switch_cost_test.dart`, 2026-11-29). Both run on the UI
/// thread, so a pass started between two keystrokes blocks the keystrokes
/// behind it: the box stops echoing, and the word arrives in bursts. The
/// old 120 ms window was shorter than an ordinary gap inside typing, so
/// that is what happened.
///
/// `testWidgets` is used for its fake clock, not for any widget.
void main() {
  group('while typing continues', () {
    testWidgets('a word typed at speed costs one pass, not one per letter', (
      tester,
    ) async {
      var passes = 0;
      final debouncer = TypingDebouncer(
        window: const Duration(milliseconds: 400),
      );

      // 150 ms a key is brisk but ordinary, and it is the case that broke:
      // longer than the old 120 ms window, so every letter started a pass.
      for (final letter in 'war_robot'.split('')) {
        debouncer.run(() => passes += 1);
        expect(letter, isNotEmpty);
        await tester.pump(const Duration(milliseconds: 150));
      }
      expect(passes, 0, reason: 'nothing may run while the word is arriving');

      await tester.pump(const Duration(milliseconds: 400));
      expect(passes, 1);
      expect(debouncer.hasPending, isFalse);
    });

    testWidgets('the last keystroke is the one that filters', (tester) async {
      String? filtered;
      final debouncer = TypingDebouncer(
        window: const Duration(milliseconds: 400),
      );

      for (final typed in ['d', 'do', 'doo', 'door']) {
        debouncer.run(() => filtered = typed);
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(milliseconds: 400));

      expect(filtered, 'door');
    });

    testWidgets('a pause mid-sentence filters, then typing on filters again', (
      tester,
    ) async {
      var passes = 0;
      final debouncer = TypingDebouncer(
        window: const Duration(milliseconds: 400),
      );

      debouncer.run(() => passes += 1);
      await tester.pump(const Duration(milliseconds: 400));
      expect(passes, 1);

      debouncer.run(() => passes += 1);
      await tester.pump(const Duration(milliseconds: 400));
      expect(passes, 2, reason: 'the second thought deserves its own pass');
    });
  });

  group('the keystrokes that cannot wait', () {
    testWidgets('emptying the box filters at once', (tester) async {
      // The unfiltered list is already cached, so there is nothing to spare
      // the thread -- and a cleared box that keeps showing matches reads as
      // broken.
      var cleared = false;
      final debouncer = TypingDebouncer(
        window: const Duration(milliseconds: 400),
      );

      debouncer.runNow(() => cleared = true);

      expect(cleared, isTrue);
      expect(debouncer.hasPending, isFalse);
    });

    testWidgets('emptying the box drops the pass the typing was owed', (
      tester,
    ) async {
      var passes = 0;
      final debouncer = TypingDebouncer(
        window: const Duration(milliseconds: 400),
      );

      debouncer.run(() => passes += 1);
      debouncer.runNow(() => passes += 100);
      await tester.pump(const Duration(seconds: 2));

      expect(passes, 100, reason: 'the stale query must not land afterwards');
    });

    testWidgets('cancelling drops the pending pass', (tester) async {
      // The window closing on a pending filter must not call setState after
      // dispose.
      var passes = 0;
      final debouncer = TypingDebouncer(
        window: const Duration(milliseconds: 400),
      );

      debouncer.run(() => passes += 1);
      expect(debouncer.hasPending, isTrue);
      debouncer.cancel();
      await tester.pump(const Duration(seconds: 2));

      expect(passes, 0);
      expect(debouncer.hasPending, isFalse);
    });
  });

  test('the default window clears the gaps inside typing', () {
    // Below about 300 ms the window falls inside ordinary typing and the
    // filter runs mid-word, which is the bug. Above about 700 ms the list
    // feels detached from the box.
    expect(typingPauseMs, greaterThanOrEqualTo(300));
    expect(typingPauseMs, lessThanOrEqualTo(700));
  });
}

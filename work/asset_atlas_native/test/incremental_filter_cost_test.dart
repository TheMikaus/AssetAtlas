@Tags(['benchmark'])
library;

import 'dart:io';
import 'dart:math';

import 'package:asset_atlas_native/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// What a list refresh costs, before and after, against the real catalog.
///
/// Before: an asset changing meant deriving both lists again -- a filter pass
/// and a collapse over every asset, twice. After: a patch of the rows that
/// one asset affects. Both are measured here in one process over identical
/// data, which is the only way the ratio means anything.
///
/// Read-only, and it never writes to the catalog.
///
/// Run with:
///   ATLAS_BENCH=1 ATLAS_CATALOG_DB=`asset_atlas_native.db` \
///     flutter test test/incremental_filter_cost_test.dart
void main() {
  final dbPath = Platform.environment['ATLAS_CATALOG_DB'];
  final enabled = Platform.environment['ATLAS_BENCH'] == '1' && dbPath != null;

  test(
    'deriving the list against patching it',
    () async {
      sqfliteFfiInit();
      final database = await databaseFactoryFfi.openDatabase(
        dbPath!,
        options: OpenDatabaseOptions(readOnly: true),
      );
      final rows = await database.rawQuery(
        'select name, path, relative_path, source_root, source_name, ext, '
        'type, size, modified_ms from catalog_assets',
      );
      final catalog = [
        for (final row in rows)
          AssetItem(
            id: row['path'] as String,
            name: row['name'] as String,
            path: row['path'] as String,
            relativePath: (row['relative_path'] as String?) ?? '',
            sourceRoot: (row['source_root'] as String?) ?? '',
            sourceName: (row['source_name'] as String?) ?? '',
            ext: ((row['ext'] as String?) ?? '').toLowerCase(),
            type: (row['type'] as String?) ?? '',
            size: (row['size'] as int?) ?? 0,
            modified: DateTime.fromMillisecondsSinceEpoch(
              (row['modified_ms'] as int?) ?? 0,
            ),
            tags: const [],
          ),
      ];
      await database.close();

      final ordered = sortAssets(catalog, AssetSortMode.path);
      final index = TwinIndex.of(catalog);

      AssetFilterPass passFor(String query) => AssetFilterPass.build(
        query: query,
        typeFilter: 'all',
        rigFilter: 'all',
        modelTextureFilter: 'all',
        hideIgnored: true,
        hideZipAssets: false,
        folderFilter: null,
        characterRig: null,
        characterSignature: null,
        characterPath: null,
        catalog: catalog,
        ordered: ordered,
        rigBonesBySignature: const {},
        modelHasValidTextures: const {},
        onNeedsModelKind: (_) {},
        onNeedsTextureValidation: (_) {},
      );

      AssetListView derive(String query, {bool collapse = true}) =>
          AssetListView.derive(
            ordered: ordered,
            pass: passFor(query),
            collapse: collapse,
            groupFor: index.groupFor,
          );

      stdout.writeln('');
      stdout.writeln('catalog ${catalog.length} assets');

      // Warm whatever is cached per asset (twin keys, sort keys, search text)
      // so the numbers below are the steady state, not first touch.
      derive('door');

      double deriveMs(String query) {
        final clock = Stopwatch()..start();
        final view = derive(query);
        final rowCount = view.collapsed.rows.length;
        clock.stop();
        stdout.writeln(
          '  derive "${query.isEmpty ? '(no query)' : query}": '
          '${clock.elapsedMilliseconds} ms, $rowCount rows',
        );
        return clock.elapsedMicroseconds / 1000;
      }

      final unqueriedMs = deriveMs('');
      final queriedMs = deriveMs('door');
      // A refresh derives both: the rows, and the denominator the count shows.
      final refreshMs = unqueriedMs + queriedMs;

      // The patch path, on the lists a refresh would have thrown away. Both of
      // them, because that is what a change costs in the app: the rows and the
      // denominator beside them. The unqueried one is the expensive side -- a
      // row inserted into 360,814 of them moves the tail of the list.
      final queried = derive('door');
      final unqueried = derive('');
      final passes = {'door': passFor('door'), '': passFor('')};
      final views = {'door': queried, '': unqueried};
      const samples = 2000;

      double patchUs(String query) {
        final view = views[query]!;
        final pass = passes[query]!;
        final random = Random(3);
        final clock = Stopwatch()..start();
        for (var step = 0; step < samples; step += 1) {
          final asset = ordered[random.nextInt(ordered.length)];
          asset.ignored = !asset.ignored;
          if (!view.canApply([asset])) {
            fail('the view refused a patch at step $step');
          }
          if (!view.applyChanges([asset], pass)) {
            fail('the patch did not finish at step $step');
          }
        }
        clock.stop();
        final each = clock.elapsedMicroseconds / samples;
        stdout.writeln(
          '  patch "${query.isEmpty ? '(no query)' : query}" '
          '(${view.collapsed.rows.length} rows): '
          '${each.toStringAsFixed(1)} us per changed asset '
          '($samples samples)',
        );
        return each;
      }

      // The same sequence through both, so the total is what one changed asset
      // costs the app. A cost measurement only: that the patched list is the
      // derived list is what incremental_filter_test.dart is for.
      final perPatchUs = patchUs('') + patchUs('door');

      stdout.writeln(
        '  both lists: ${perPatchUs.toStringAsFixed(1)} us per changed asset',
      );
      stdout.writeln(
        '  a refresh was ${refreshMs.toStringAsFixed(0)} ms; '
        '${(refreshMs * 1000 / perPatchUs).toStringAsFixed(0)}x',
      );

      // What the crossover in defaultRowSpliceLimit rests on: a burst of
      // verdicts arriving together, applied each way, on the big list.
      double burstMs(int size, int spliceLimit) {
        final view = AssetListView.derive(
          ordered: ordered,
          pass: passFor(''),
          collapse: true,
          groupFor: index.groupFor,
          spliceLimit: spliceLimit,
        );
        final pass = passFor('');
        final random = Random(5);
        const bursts = 20;
        final clock = Stopwatch();
        for (var step = 0; step < bursts; step += 1) {
          final burst = <AssetItem>{};
          while (burst.length < size) {
            final asset = ordered[random.nextInt(ordered.length)];
            if (!burst.add(asset)) continue;
            asset.ignored = !asset.ignored;
          }
          clock.start();
          if (!view.applyChanges(burst, pass)) {
            fail('the patch did not finish');
          }
          clock.stop();
        }
        final each = clock.elapsedMicroseconds / bursts / 1000;
        stdout.writeln(
          '  burst of $size, '
          '${spliceLimit == 0 ? 'in one pass' : 'splicing '}: '
          '${each.toStringAsFixed(1)} ms',
        );
        return each;
      }

      for (final size in [1, 2, 4, 6, 8, 16, 100]) {
        burstMs(size, 0);
        burstMs(size, 1 << 20);
      }

      // Not a threshold on the machine's speed, which varies: a patch has to
      // be orders cheaper than a derivation or this change has no point.
      expect(perPatchUs, lessThan(refreshMs * 1000 / 100));
    },
    skip: enabled ? null : 'set ATLAS_BENCH=1 and ATLAS_CATALOG_DB to run',
  );
}

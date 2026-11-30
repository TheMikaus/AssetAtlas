import 'dart:math';

import 'package:asset_atlas_native/main.dart';
import 'package:flutter_test/flutter_test.dart';

/// Patching the list for a changed asset has to give the same list as
/// deriving it again.
///
/// A refresh used to be a filter pass and a collapse over the whole catalog,
/// twice: 2 x (485 ms + 198 ms) on Mike's library, measured 2026-11-29, all
/// of it on the UI thread, for one texture verdict. [AssetListView] patches
/// the rows instead. The risk that buys is divergence -- a list that drifts
/// from what the filters actually say -- so most of this file is one
/// property: after any change, the patched list equals the derived one, row
/// for row and member for member.
AssetItem _asset(
  String path, {
  String type = 'model',
  bool ignored = false,
  String? modelKind,
}) {
  final name = path.split(RegExp(r'[\\/:]+')).last;
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  return AssetItem(
    id: path,
    name: name,
    path: path,
    relativePath: name,
    sourceRoot: r'Z:\Assets',
    sourceName: 'Assets',
    ext: ext,
    type: type,
    size: 1,
    modified: DateTime.fromMillisecondsSinceEpoch(0),
    tags: const [],
    ignored: ignored,
    modelKind: modelKind,
  );
}

/// One model as the catalog really holds it: the source FBX and three Unreal
/// builds of the same mesh, which collapse to one row.
List<AssetItem> _versionsOf(String model) => [
  _asset(
    r'zip:Z:\Assets\Synty\POLYGON_SciFiSpace_SourceFiles.zip'
    '::_SourceFiles/Characters/$model.fbx',
  ),
  for (final version in ['4_19', '5_0', '5_4'])
    _asset(
      r'zip:Z:\Assets\Synty\POLYGON_SciFi_Space_Unreal_'
      '$version.zip::Content/PolygonSciFiSpace/Meshes/Characters/'
      '$model.uasset',
      type: 'unreal',
    ),
];

/// Six collapsing groups and twelve files that stand alone.
List<AssetItem> _catalog() => [
  for (final model in [
    'SK_Chr_BR_War_Robot_01',
    'SK_Chr_BR_War_Robot_02',
    'SK_Chr_Trooper_01',
    'SK_Chr_Trooper_02',
    'SM_Bld_Hangar_01',
    'SM_Prop_Crate_01',
  ])
    ..._versionsOf(model),
  for (var index = 0; index < 12; index += 1)
    _asset(
      r'Z:\Assets\Synty\Textures\T_Surface_'
      '${index.toString().padLeft(2, '0')}.png',
      type: 'texture',
    ),
];

AssetFilterPass _pass({
  required List<AssetItem> catalog,
  required List<AssetItem> ordered,
  String query = '',
  String typeFilter = 'all',
  String modelTextureFilter = 'all',
  bool hideIgnored = true,
  Map<String, bool>? verdicts,
  List<AssetItem>? wantedVerdicts,
}) => AssetFilterPass.build(
  query: query,
  typeFilter: typeFilter,
  rigFilter: 'all',
  modelTextureFilter: modelTextureFilter,
  hideIgnored: hideIgnored,
  hideZipAssets: false,
  folderFilter: null,
  characterRig: null,
  characterSignature: null,
  characterPath: null,
  catalog: catalog,
  ordered: ordered,
  rigBonesBySignature: const {},
  modelHasValidTextures: verdicts ?? <String, bool>{},
  onNeedsModelKind: (_) {},
  onNeedsTextureValidation: (asset) => wantedVerdicts?.add(asset),
);

AssetListView _derive({
  required List<AssetItem> ordered,
  required AssetFilterPass pass,
  required TwinIndex index,
  bool collapse = true,
  int? spliceLimit,
}) => AssetListView.derive(
  ordered: ordered,
  pass: pass,
  collapse: collapse,
  groupFor: index.groupFor,
  spliceLimit: spliceLimit ?? _spliceLimit,
);

/// Both ways of applying a burst: a few edits are spliced into the row list,
/// many are merged in one pass over it. Which one runs is a measured
/// crossover, so every property below is asserted of both.
const _paths = {'splicing': 1000, 'in one pass': 0};

/// Which of [_paths] the test running now takes.
int _spliceLimit = defaultRowSpliceLimit;

/// The property: a patched list is a derived list.
void _expectEqualsFullDerivation(
  AssetListView patched, {
  required List<AssetItem> ordered,
  required AssetFilterPass pass,
  required TwinIndex index,
  bool collapse = true,
  String reason = '',
}) {
  final fresh = _derive(
    ordered: ordered,
    pass: pass,
    index: index,
    collapse: collapse,
  );
  expect(
    patched.collapsed.rows.map((asset) => asset.id).toList(),
    fresh.collapsed.rows.map((asset) => asset.id).toList(),
    reason: 'rows: $reason',
  );
  expect(
    patched.collapsed.membersById.map(
      (id, members) => MapEntry(id, members.map((asset) => asset.id).toList()),
    ),
    fresh.collapsed.membersById.map(
      (id, members) => MapEntry(id, members.map((asset) => asset.id).toList()),
    ),
    reason: 'members: $reason',
  );
}

void main() {
  setUp(() {
    resetTwinProductKeyCache();
    resetTwinIndex();
    uiStageCounts.clear();
  });

  _paths.forEach((label, limit) {
    group('a patched list is a derived list, $label', () {
      setUp(() => _spliceLimit = limit);
      test('after 200 ignore toggles, collapsing', () {
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.path);
        final index = TwinIndex.of(catalog);
        var pass = _pass(catalog: catalog, ordered: ordered);
        final view = _derive(ordered: ordered, pass: pass, index: index);

        final random = Random(7);
        for (var step = 0; step < 200; step += 1) {
          final asset = catalog[random.nextInt(catalog.length)];
          asset.ignored = !asset.ignored;
          pass = _pass(catalog: catalog, ordered: ordered);
          expect(view.canApply([asset]), isTrue);
          expect(view.applyChanges([asset], pass), isTrue);
          _expectEqualsFullDerivation(
            view,
            ordered: ordered,
            pass: pass,
            index: index,
            reason: 'step $step, ${asset.name} ignored=${asset.ignored}',
          );
        }
      });

      test('after 200 ignore toggles, not collapsing', () {
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.name);
        final index = TwinIndex.of(catalog);
        var pass = _pass(catalog: catalog, ordered: ordered);
        final view = _derive(
          ordered: ordered,
          pass: pass,
          index: index,
          collapse: false,
        );

        final random = Random(11);
        for (var step = 0; step < 200; step += 1) {
          final asset = catalog[random.nextInt(catalog.length)];
          asset.ignored = !asset.ignored;
          pass = _pass(catalog: catalog, ordered: ordered);
          expect(view.applyChanges([asset], pass), isTrue);
          _expectEqualsFullDerivation(
            view,
            ordered: ordered,
            pass: pass,
            index: index,
            collapse: false,
            reason: 'step $step',
          );
        }
      });

      test('as a sweep of texture verdicts lands, one at a time', () {
        // The production case this was written for: the texture filter has no
        // verdict for anything, queues every model, and the answers arrive
        // one file at a time over tens of minutes.
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.path);
        final index = TwinIndex.of(catalog);
        final verdicts = <String, bool>{};
        final wanted = <AssetItem>[];
        var pass = _pass(
          catalog: catalog,
          ordered: ordered,
          modelTextureFilter: 'valid',
          verdicts: verdicts,
          wantedVerdicts: wanted,
        );
        final view = _derive(ordered: ordered, pass: pass, index: index);

        // The filter gates models, so the `.uasset` builds and the textures
        // are still shown; the source FBX of each group is what is waiting.
        expect(
          view.collapsed.rows.any((asset) => asset.ext == 'fbx'),
          isFalse,
          reason: 'nothing is judged yet',
        );
        expect(wanted, isNotEmpty, reason: 'and every model was queued');

        final random = Random(13);
        final queue = [...wanted];
        for (var step = 0; queue.isNotEmpty; step += 1) {
          final asset = queue.removeAt(random.nextInt(queue.length));
          // Half of them have a texture, which is what makes rows appear and
          // groups change which file they show. Alternating rather than
          // random, so both answers are certain to arrive.
          verdicts[asset.id] = step.isEven;
          pass = _pass(
            catalog: catalog,
            ordered: ordered,
            modelTextureFilter: 'valid',
            verdicts: verdicts,
          );
          expect(view.applyChanges([asset], pass), isTrue);
          _expectEqualsFullDerivation(
            view,
            ordered: ordered,
            pass: pass,
            index: index,
            reason: 'verdict $step for ${asset.name}',
          );
        }
        expect(
          view.collapsed.rows.any((asset) => asset.ext == 'fbx'),
          isTrue,
          reason: 'the ones with a texture are shown now',
        );
      });

      test('when a whole group is hidden and then one file comes back', () {
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.path);
        final index = TwinIndex.of(catalog);
        final group = index.groupFor(ordered.first.twinKey);
        expect(group.length, 4, reason: 'the fixture group is four files');

        var pass = _pass(catalog: catalog, ordered: ordered);
        final view = _derive(ordered: ordered, pass: pass, index: index);
        final before = view.collapsed.rows.length;

        for (final member in group) {
          member.ignored = true;
          pass = _pass(catalog: catalog, ordered: ordered);
          expect(view.applyChanges([member], pass), isTrue);
          _expectEqualsFullDerivation(
            view,
            ordered: ordered,
            pass: pass,
            index: index,
            reason: 'hiding ${member.name}',
          );
        }
        expect(
          view.collapsed.rows.length,
          before - 1,
          reason: 'the group is one row, so hiding all of it loses one row',
        );

        // The .uasset build alone: the row has to come back, showing a file
        // that is not the one it showed before.
        final uasset = group.firstWhere((asset) => asset.ext == 'uasset');
        uasset.ignored = false;
        pass = _pass(catalog: catalog, ordered: ordered);
        expect(view.applyChanges([uasset], pass), isTrue);
        _expectEqualsFullDerivation(
          view,
          ordered: ordered,
          pass: pass,
          index: index,
          reason: 'the uasset alone',
        );
        expect(
          view.collapsed.rows.map((asset) => asset.id),
          contains(uasset.id),
        );
      });

      test('when the file a group shows is the one hidden', () {
        // The representative is the drawable file. Hide it and the row has to
        // keep its place, change which file it shows, and re-key its members.
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.path);
        final index = TwinIndex.of(catalog);
        var pass = _pass(catalog: catalog, ordered: ordered);
        final view = _derive(ordered: ordered, pass: pass, index: index);

        final shown = view.collapsed.rows.firstWhere(
          (asset) => asset.ext == 'fbx',
        );
        expect(
          view.collapsed.membersById[shown.id]?.length,
          4,
          reason: 'it stands for its group',
        );

        shown.ignored = true;
        pass = _pass(catalog: catalog, ordered: ordered);
        expect(view.applyChanges([shown], pass), isTrue);
        _expectEqualsFullDerivation(
          view,
          ordered: ordered,
          pass: pass,
          index: index,
          reason: 'the shown file hidden',
        );
        expect(
          view.collapsed.membersById.containsKey(shown.id),
          isFalse,
          reason: 'the old representative must not still key the group',
        );
      });

      test('after 150 random bursts of one to six assets', () {
        // A burst is staged whole and merged in one pass, so changes inside
        // one can cancel each other: a row staged to arrive and then taken
        // away was never in the list. Two files of one group in the same
        // burst do exactly that.
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.path);
        final index = TwinIndex.of(catalog);
        var pass = _pass(catalog: catalog, ordered: ordered);
        final view = _derive(ordered: ordered, pass: pass, index: index);

        final random = Random(23);
        for (var step = 0; step < 150; step += 1) {
          final burst = <AssetItem>{};
          final size = 1 + random.nextInt(6);
          while (burst.length < size) {
            final asset = catalog[random.nextInt(catalog.length)];
            // Drawn twice is one change, not two: toggling it again would
            // put it back and make the burst a no-op for that file.
            if (!burst.add(asset)) continue;
            asset.ignored = !asset.ignored;
          }
          pass = _pass(catalog: catalog, ordered: ordered);
          expect(view.canApply(burst), isTrue);
          expect(view.applyChanges(burst, pass), isTrue);
          _expectEqualsFullDerivation(
            view,
            ordered: ordered,
            pass: pass,
            index: index,
            reason: 'burst $step of ${burst.length}',
          );
        }
      });

      test('when several assets change at once', () {
        final catalog = _catalog();
        final ordered = sortAssets(catalog, AssetSortMode.path);
        final index = TwinIndex.of(catalog);
        var pass = _pass(catalog: catalog, ordered: ordered);
        final view = _derive(ordered: ordered, pass: pass, index: index);

        // Two from one group and two loners, in one batch, which is what a
        // coalesced burst of verdicts looks like.
        final batch = [
          ...index.groupFor(ordered.first.twinKey).take(2),
          ...catalog.where((asset) => asset.type == 'texture').take(2),
        ];
        for (final asset in batch) {
          asset.ignored = true;
        }
        pass = _pass(catalog: catalog, ordered: ordered);
        expect(view.canApply(batch), isTrue);
        expect(view.applyChanges(batch, pass), isTrue);
        _expectEqualsFullDerivation(
          view,
          ordered: ordered,
          pass: pass,
          index: index,
          reason: 'a batch of four',
        );
      });
    });
  });

  group('what a patch costs', () {
    test('no filter pass and no collapse run for one', () {
      final catalog = _catalog();
      final ordered = sortAssets(catalog, AssetSortMode.path);
      final index = TwinIndex.of(catalog);
      final pass = _pass(catalog: catalog, ordered: ordered);
      final view = _derive(ordered: ordered, pass: pass, index: index);
      final before = view.collapsed.rows.length;

      uiStageCounts.clear();
      final asset = catalog.firstWhere((item) => item.type == 'texture');
      asset.ignored = true;
      expect(
        view.applyChanges([asset], _pass(catalog: catalog, ordered: ordered)),
        isTrue,
      );

      expect(
        view.collapsed.rows.length,
        before - 1,
        reason: 'the list did change',
      );
      // Both stages are what a refresh used to cost, every time, over the
      // whole catalog.
      expect(uiStageCounts['filter'] ?? 0, 0);
      expect(uiStageCounts['collapse'] ?? 0, 0);
    });

    test('a change the filters cannot see touches nothing', () {
      final catalog = _catalog();
      final ordered = sortAssets(catalog, AssetSortMode.path);
      final index = TwinIndex.of(catalog);
      // Ignoring is not being hidden here, so an ignore toggle is invisible.
      final pass = _pass(
        catalog: catalog,
        ordered: ordered,
        hideIgnored: false,
      );
      final view = _derive(ordered: ordered, pass: pass, index: index);
      final rows = view.collapsed;

      catalog.first.ignored = true;
      expect(view.applyChanges([catalog.first], pass), isTrue);
      expect(
        view.collapsed,
        same(rows),
        reason: 'nothing changed, so not even the row list is rebuilt',
      );
    });
  });

  group('when the view cannot be trusted', () {
    test('a re-sorted catalog is refused rather than patched', () {
      final catalog = _catalog();
      final ordered = sortAssets(catalog, AssetSortMode.path);
      final index = TwinIndex.of(catalog);
      final pass = _pass(catalog: catalog, ordered: ordered);
      final view = _derive(ordered: ordered, pass: pass, index: index);

      // Something else derives a list in another order, which re-stamps
      // every asset's slot. The first view is now describing positions
      // nothing holds.
      _derive(ordered: ordered.reversed.toList(), pass: pass, index: index);

      expect(view.canApply([ordered.first]), isFalse);
    });

    test('an asset the view has never seen is refused', () {
      final catalog = _catalog();
      final ordered = sortAssets(catalog, AssetSortMode.path);
      final index = TwinIndex.of(catalog);
      final pass = _pass(catalog: catalog, ordered: ordered);
      final view = _derive(ordered: ordered, pass: pass, index: index);

      final stranger = _asset(
        r'Z:\Assets\Elsewhere\T_New.png',
        type: 'texture',
      );
      expect(view.canApply([stranger]), isFalse);
    });
  });
}

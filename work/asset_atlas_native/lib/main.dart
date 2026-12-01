import 'dart:async';
import 'dart:isolate';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:math' as math;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audioplayers/audioplayers.dart';
import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'visual_tag_queue.dart';
import 'visual_tagging.dart';

/// What the command line asked for.
///
/// The strip's button needs somebody to press it, which is fine for a pass
/// over one newly scanned folder and no use for the whole library: that is
/// an 18-hour job that wants to run with nobody watching.
class StartupOptions {
  const StartupOptions({
    this.tagAll = false,
    this.renderLanes,
    this.tagMode,
    this.tagForce = false,
  });

  /// Start tagging the whole library as soon as the catalog is restored.
  final bool tagAll;

  /// Renders in flight at once, or null to leave the queue's own default.
  final int? renderLanes;

  /// How hard a tagging run may push the machine, or null for the saved
  /// setting. An explicit `--tag-lanes` still wins over the mode's lanes.
  final TaggingMode? tagMode;

  /// Embed again even where a vector exists -- `--tag-force`.
  final bool tagForce;
}

/// Reads `--tag-all` and `--tag-lanes=N`.
///
/// A bad value is ignored rather than fatal. The alternative is an app that
/// refuses to open because of a typo in a flag, and the flag is a
/// convenience: anything it cannot understand leaves the default in place.
StartupOptions parseStartupOptions(List<String> arguments) {
  const lanesFlag = '--tag-lanes=';
  const modeFlag = '--tag-mode=';
  var tagAll = false;
  var force = false;
  int? lanes;
  TaggingMode? mode;
  for (final argument in arguments) {
    if (argument == '--tag-all') {
      tagAll = true;
      continue;
    }
    if (argument == '--tag-force') {
      force = true;
      continue;
    }
    if (argument.startsWith(lanesFlag)) {
      final value = int.tryParse(argument.substring(lanesFlag.length).trim());
      // Capped rather than trusted. Each lane is a subprocess and an
      // isolate, and a mistyped 400 would ask the machine for 400 of each.
      if (value != null && value >= 1 && value <= 32) lanes = value;
      continue;
    }
    if (argument.startsWith(modeFlag)) {
      final name = argument.substring(modeFlag.length).trim().toLowerCase();
      // Only a name this knows. An unknown one leaves the saved setting
      // alone rather than silently choosing for the user.
      for (final candidate in TaggingMode.values) {
        if (candidate.name == name) mode = candidate;
      }
    }
  }
  return StartupOptions(
    tagAll: tagAll,
    renderLanes: lanes,
    tagMode: mode,
    tagForce: force,
  );
}

Future<void> main(List<String> arguments) async {
  final options = parseStartupOptions(arguments);
  WidgetsFlutterBinding.ensureInitialized();
  initializeFbxLogPath();
  if (enableFbxLogs) {
    try {
      File(fbxLogFilePath).writeAsStringSync('', mode: FileMode.write);
    } catch (_) {
      // Ignore inability to reset log file.
    }
    fbxLog('FBX logging enabled. File: $fbxLogFilePath');
  }
  // Restoring this before the first frame keeps a clip from briefly showing
  // the stick figure when a character was already chosen.
  await AnimationCharacter.instance.load();
  runApp(AssetAtlasApp(options: options));
}

const imageExts = {'png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp', 'psd'};
const textureExts = {
  'png',
  'jpg',
  'jpeg',
  'webp',
  'bmp',
  'psd',
  'tga',
  'dds',
  'tif',
  'tiff',
};
const audioExts = {'wav', 'mp3', 'flac', 'ogg', 'midi', 'mid'};
const modelExts = {'obj', 'fbx', 'gltf', 'glb', 'blend', 'dae', 'stl'};

/// Unreal's own asset files: cooked or imported, and unreadable outside the
/// engine.
///
/// Indexed but never previewed. The Unreal build of a Synty pack contains
/// nothing else -- `Unreal_PolygonPirates` is 636 `.uasset` and 2 `.umap` with
/// not one FBX among them -- so leaving them out made those archives look
/// empty, which reads as a broken scanner rather than as the truth about what
/// is in the file.
const unrealExts = {'uasset', 'umap', 'uexp', 'ubulk'};
const archiveExts = {'zip'};

/// A ceiling on entries read out of one archive's directory.
///
/// A safety valve against something pathological, not a quality setting: the
/// largest archive in this library holds a few thousand entries, and reading
/// the directory costs no more than that whatever the archive weighs.
///
/// There used to be a companion byte cap as well, and it was quietly the
/// biggest hole in the catalog. Archives were read by slurping the whole file
/// into memory, so anything over 128MB had to be skipped -- which silently
/// dropped 49 Synty archives holding 66,441 indexable entries, 3,284 of them
/// FBX, against the 73,865 the catalog did have. Reads come off the central
/// directory now (`InputFileStream`), so a 2GB archive opens as cheaply as a
/// 2MB one and there is nothing left for a byte cap to protect.
const maxZipEntriesToInspect = 200000;

/// How many archives keep an open file handle for reading entries.
const maxZipArchiveCacheEntries = 8;

/// How long an archive stays open after the last entry read.
///
/// An open handle is what makes browsing cheap -- reopening costs 20-40ms of
/// directory parsing, and scrolling a grid reads hundreds of entries -- but on
/// Windows it also blocks renaming or deleting that archive. Nobody expects a
/// browser to lock the file they are trying to reorganise, so the handles are
/// dropped shortly after the reading stops.
const zipArchiveIdleTimeout = Duration(seconds: 5);

/// How many bytes of decoded texture to keep.
///
/// Decoded means raw RGBA, so the size on disk is no guide: this library's
/// packs use 2048x2048 atlases (16MB each) and 4096x4096 ones (64MB each),
/// and ten models out of POLYGON_SciFi_Horror between them wanted 128MB in
/// two textures. 256MB would hold that pack and little more, so the budget
/// is 512MB: the failure mode of a cache too small is evicting a texture
/// just before the next asset asks for it, which costs the read it was meant
/// to save. Atlas sits around 500MB with the catalog loaded, so this is a
/// real increase and a deliberate one.
///
/// It is a cache of bytes, not of images: nothing here holds a file handle or
/// a GPU resource, so the only cost is the memory.
///
/// Not const only so tests can shrink it and watch eviction happen without
/// writing half a gigabyte of fixtures. Nothing in the app assigns to it.
var maxTextureBitmapCacheBytes = 512 * 1024 * 1024;
const appVersion = '1.10.54';
const _maxConcurrentModelValidations = 3;

/// How many chunks are classified at once.
///
/// Each worker holds one archive in memory while it works through a chunk, and
/// the largest here is ~126 MB, so this is capped well below the core count:
/// the ceiling is memory, not CPU. Two cores are left for the UI isolate and
/// the importer subprocesses the workers drive.
final _classificationWorkerCount = math.max(
  1,
  math.min(6, Platform.numberOfProcessors - 2),
);

/// Assets per worker chunk. Bigger amortises opening the archive; smaller
/// makes progress visible sooner.
const fbxClassifyChunkSize = 400;
const enableFbxLogs = true;
String fbxLogFilePath =
    '${Directory.systemTemp.path}${Platform.pathSeparator}asset_atlas_fbx.log';
const ignoredFolderNames = {
  '__macosx',
  '.git',
  '.vs',
  '.vscode',
  '.idea',
  'binaries',
  'deriveddatacache',
  'intermediate',
  'saved',
};

void fbxLog(String message) {
  if (!enableFbxLogs) return;
  developer.log(message, name: 'AssetAtlas.FBX');
  final line = '${DateTime.now().toIso8601String()} | $message\n';
  try {
    File(
      fbxLogFilePath,
    ).writeAsStringSync(line, mode: FileMode.append, flush: false);
  } catch (_) {
    // Console logs still provide diagnostics if file logging is unavailable.
  }
}

/// What the UI isolate has been doing, for [UiStallWatchdog].
///
/// One count per call of a stage that can take hundreds of milliseconds, not
/// one per asset: the point is to name the work, not to measure it. Globals
/// are per isolate, so a worker isolate rasterising a frame never lands in
/// the window's tally.
final uiStageCounts = <String, int>{};

void countUiStage(String stage) {
  uiStageCounts[stage] = (uiStageCounts[stage] ?? 0) + 1;
}

/// The stages in [counts], busiest first: `sort x2, filter x4`.
String describeUiStages(Map<String, int> counts) {
  if (counts.isEmpty) return 'nothing instrumented ran';
  final stages = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      return byCount != 0 ? byCount : a.compareTo(b);
    });
  return [for (final stage in stages) '$stage x${counts[stage]}'].join(', ');
}

/// A gap this long between timer ticks means the event loop stopped turning.
///
/// 750 ms is well past a slow frame and well short of the seconds that ruin
/// a window.
const uiStallThresholdMs = 750;

/// The line to log for a [gapMs] gap between ticks, or null if it was
/// ordinary.
///
/// A blocked UI isolate cannot drain a subprocess pipe, answer the bridge or
/// draw: a model load behind one takes as long as the block, because the
/// importer fills its 64 KB stdout pipe and then waits for a reader that is
/// not running. Which stage froze the window cost a whole session to guess
/// at, so it is measured here instead.
String? uiStallReport(int gapMs, Map<String, int> counts) {
  if (gapMs < uiStallThresholdMs) return null;
  return 'UI thread blocked for $gapMs ms; ${describeUiStages(counts)}';
}

/// Logs what ran whenever the event loop stops turning.
///
/// The lateness of this timer's own tick is the measurement: nothing else on
/// the UI isolate can report a block, because a blocked isolate cannot run
/// the reporter either.
class UiStallWatchdog {
  UiStallWatchdog._();

  static Timer? _timer;
  static var _last = DateTime.now();

  static void start() {
    if (_timer != null) return;
    _last = DateTime.now();
    uiStageCounts.clear();
    _timer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final now = DateTime.now();
      final gapMs = now.difference(_last).inMilliseconds;
      _last = now;
      final report = uiStallReport(gapMs, uiStageCounts);
      if (report != null) fbxLog(report);
      uiStageCounts.clear();
    });
  }

  static void stop() {
    _timer?.cancel();
    _timer = null;
  }
}

void initializeFbxLogPath() {
  final cwd = Directory.current;
  final inProject = File(
    '${cwd.path}${Platform.pathSeparator}pubspec.yaml',
  ).existsSync();
  final nestedProject = File(
    '${cwd.path}${Platform.pathSeparator}work${Platform.pathSeparator}asset_atlas_native${Platform.pathSeparator}pubspec.yaml',
  ).existsSync();

  Directory? targetDir;
  if (inProject) {
    targetDir = Directory('${cwd.path}${Platform.pathSeparator}logs');
  } else if (nestedProject) {
    targetDir = Directory(
      '${cwd.path}${Platform.pathSeparator}work${Platform.pathSeparator}asset_atlas_native${Platform.pathSeparator}logs',
    );
  }

  if (targetDir == null) return;
  try {
    if (!targetDir.existsSync()) {
      targetDir.createSync(recursive: true);
    }
    fbxLogFilePath =
        '${targetDir.path}${Platform.pathSeparator}asset_atlas_fbx.log';
  } catch (_) {
    // Keep system temp fallback path.
  }
}

class AssetAtlasApp extends StatelessWidget {
  const AssetAtlasApp({
    this.enablePersistence = true,
    this.options = const StartupOptions(),
    super.key,
  });

  final bool enablePersistence;
  final StartupOptions options;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Asset Atlas Native',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xff2f5f8f),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
      ),
      home: CatalogScreen(
        enablePersistence: enablePersistence,
        options: options,
      ),
    );
  }
}

class CatalogScreen extends StatefulWidget {
  const CatalogScreen({
    this.enablePersistence = true,
    this.options = const StartupOptions(),
    super.key,
  });

  final bool enablePersistence;
  final StartupOptions options;

  @override
  State<CatalogScreen> createState() => _CatalogScreenState();
}

class _CatalogScreenState extends State<CatalogScreen> {
  final db = AssetAtlasDatabase.instance;
  final assets = <AssetItem>[];

  /// The bone names behind each rig signature in the catalog, read once when
  /// it opens. A few dozen entries: rigs repeat across thousands of files.
  final rigBonesBySignature = <String, List<String>>{};

  /// How hard a tagging run may push this machine. Saved between runs.
  TaggingMode _taggingMode = TaggingMode.balanced;

  /// One row per model instead of one row per file. Saved between runs.
  ///
  /// On by default: `war_robot_01` is seven files in this library -- the
  /// source FBX and six Unreal builds of it -- and seven rows of the same
  /// robot is not what anyone is looking for.
  bool collapseVersions = true;

  Future<void> _loadCollapseVersions() async {
    try {
      final saved = await db.readSetting(collapseVersionsKey);
      if (!mounted || saved == null) return;
      setState(() => collapseVersions = saved == 'true');
    } catch (error) {
      fbxLog('Could not read the collapse setting: $error');
    }
  }

  Future<void> _setCollapseVersions(bool value) async {
    setState(() => collapseVersions = value);
    try {
      await db.writeSetting(collapseVersionsKey, '$value');
    } catch (error) {
      fbxLog('Could not save the collapse setting: $error');
    }
  }

  Future<void> _loadTaggingMode() async {
    try {
      final saved = await db.readSetting(taggingModeKey);
      if (!mounted) return;
      setState(() {
        _taggingMode = widget.options.tagMode ?? taggingModeByName(saved);
      });
    } catch (error) {
      fbxLog('Could not read the tagging mode: $error');
    }
  }

  Future<void> _setTaggingMode(TaggingMode mode) async {
    setState(() => _taggingMode = mode);
    try {
      await db.writeSetting(taggingModeKey, mode.name);
    } catch (error) {
      fbxLog('Could not save the tagging mode: $error');
    }
  }
  final selectedIds = <String>{};
  final sourceRoots = <String>{};

  /// True when the persisted catalog was scanned under older rules than the
  /// scanner now applies, so the counts understate what the folders hold.
  bool catalogRulesStale = false;

  /// Narrows the folder tree to names containing this. Distinct from
  /// [folderFilter], which is the folder the asset list is narrowed to.
  String folderTreeFilter = '';
  final TextEditingController folderFilterController = TextEditingController();

  /// Scans every source again, in order. What a catalog saved under older
  /// rules needs, and otherwise a long way round to the Scan button.
  /// Walk every source again, keeping what is still true.
  ///
  /// `force` discards every probed classification and starts over, which is
  /// hours of importer runs for this library -- so it is a separate button,
  /// not the default.
  /// Start tagging [scope], or report why it cannot be.
  Future<void> _startVisualTagging(TagScope scope) async {
    if (_tagQueue?.isRunning ?? false) return;
    final script = embedderScriptPath();
    if (script == null) {
      setState(() => _tagUnavailable =
          'atlas_embed.py was not found beside the app. Visual tagging needs '
          'work/atlas_mcp next to the executable.');
      return;
    }
    setState(() {
      _tagUnavailable = null;
      _tagProgress = const TagProgress(state: TagState.starting);
    });
    final python = await findEmbedderPython(script: script);
    if (!mounted) return;
    if (python == null) {
      setState(() {
        _tagUnavailable =
            'No Python on PATH could run the embedder. It needs onnxruntime, '
            'Pillow, numpy and sentencepiece -- see '
            'work/atlas_mcp/README.md.';
        _tagProgress = const TagProgress(state: TagState.idle);
      });
      return;
    }

    final folder = db.catalogDirectory;
    if (folder == null) {
      setState(() => _tagUnavailable =
          'The catalog is not open yet, and the embedding store lives beside '
          'it.');
      return;
    }
    final separator = Platform.pathSeparator;
    final queue = VisualTagQueue(
      python: python,
      script: script,
      vectorsPath: '$folder${separator}embeddings.f32',
      indexPath: '$folder${separator}embeddings_index.sqlite',
      // The app's own renderer, which is the point: what gets embedded is
      // what the app shows.
      renderAsset: (path, size) async {
        final asset = assets.firstWhere(
          (candidate) => candidate.path == path,
          orElse: () => throw StateError('$path is no longer catalogued'),
        );
        final drawn = await renderAsset(
          asset,
          allAssets: assets,
          size: size,
        );
        return drawn.png;
      },
      // There is no bridge in the way here -- the renderer is in this
      // process -- so the only way it "stops" is the app shutting down.
      isRendererAlive: () async => mounted,
      // The mode sets all three; an explicit --tag-lanes still wins, which
      // is what that flag was for before modes existed.
      renderConcurrency: widget.options.renderLanes ?? _taggingMode.lanes,
      threads: _taggingMode.threadsOn(Platform.numberOfProcessors),
      paceMs: _taggingMode.paceMs,
      force: widget.options.tagForce,
      onProgress: (progress) {
        if (!mounted) return;
        setState(() => _tagProgress = progress);
      },
    );
    _tagQueue = queue;
    await queue.start(scope);
    if (mounted) unawaited(_loadTaggedCounts());
  }

  Future<void> _loadTaggedCounts() async {
    final counts = await readTaggedCounts(db.catalogDirectory);
    if (!mounted || counts == null) return;
    setState(() => _taggedCounts = counts);
  }

  Future<void> _rescanAllSources({bool force = false}) async {
    for (final root in sourceRoots.toList()) {
      await scanFolder(root, force: force);
    }
  }
  final searchController = TextEditingController();

  AssetItem? active;
  String? activeProjectId;
  String? activeProjectName;
  bool loadingPersisted = true;
  String query = '';
  String typeFilter = 'all';

  /// `all`, `compatible`, or a [RigFamily] name.
  String rigFilter = 'all';
  String modelTextureFilter = 'all';
  bool hideIgnored = true;
  bool hideZipAssets = false;
  bool scanning = false;
  double assetListWidth = 420;
  double filterPanelWidth = 260;
  bool gridMode = false;
  AssetSortMode sortMode = AssetSortMode.path;
  String? _lastSelectionAnchorId;
  String? folderFilter;
  final expandedFolders = <String>{};
  final TypingDebouncer _searchDebounce = TypingDebouncer();
  final TypingDebouncer _folderFilterDebounce = TypingDebouncer();
  ScanHandle? _activeScan;

  /// Visual tagging, running behind everything else.
  ///
  /// Created on demand, because it starts a Python child process holding
  /// 325 MB of model and most sessions never ask for one.
  VisualTagQueue? _tagQueue;
  TagProgress _tagProgress = const TagProgress(state: TagState.idle);
  String? _tagUnavailable;

  /// What earlier runs left in the store, read once at startup and again
  /// when a run ends.
  TaggedCounts? _taggedCounts;

  /// Redraws the list for a burst of background verdicts once.
  late final ListRefreshCoalescer _listRefresh = ListRefreshCoalescer(
    onRefresh: () {
      if (!mounted) return;
      final changed = _pendingListChanges.toList();
      _pendingListChanges.clear();
      setState(() => _applyOrInvalidate(changed));
    },
  );

  /// The assets a coalesced refresh has to account for. Identity, not id:
  /// these are the objects the list is holding.
  final _pendingListChanges = <AssetItem>{};

  /// Patch the lists for [changed], or re-derive them if that is not
  /// possible. Call inside [setState].
  void _applyOrInvalidate(Iterable<AssetItem> changed) {
    if (!_applyAssetChanges(changed)) _invalidateAssetViews();
  }

  /// Bumped whenever something that affects filtering changes without the
  /// catalog itself changing: an ignore toggle, a texture validation result, an
  /// FBX classification.
  int _listEpoch = 0;
  List<AssetItem>? _sortedCache;
  String? _sortedCacheKey;
  AssetListView? _filteredCache;
  String? _filteredCacheKey;
  List<FolderNode>? _folderRootsCache;
  int _folderRootsRevision = -1;
  ScanStatus status = const ScanStatus('Ready', 'Choose a folder to catalog.');
  final modelHasValidTextures = <String, bool>{};
  final _modelValidationInFlight = <String>{};
  final _modelKindInFlight = <String>{};
  final Queue<AssetItem> _modelKindQueue = Queue<AssetItem>();
  bool _processingModelKindQueue = false;
  int _modelKindClassified = 0;
  int _classificationFailures = 0;
  final Queue<AssetItem> _modelValidationQueue = Queue<AssetItem>();
  bool _processingModelValidationQueue = false;
  final List<String> _assetHistory = <String>[];
  int _assetHistoryIndex = -1;

  /// Incremented whenever the catalog contents change. Preview widgets compare
  /// this to decide whether a cached import is still valid; comparing list
  /// lengths missed same-size changes.
  int catalogRevision = 0;

  bool get canGoBackInHistory => _assetHistoryIndex > 0;
  bool get canGoForwardInHistory =>
      _assetHistoryIndex >= 0 && _assetHistoryIndex < _assetHistory.length - 1;

  @override
  void initState() {
    super.initState();
    if (widget.enablePersistence) {
      status = const ScanStatus(
        'Starting up',
        'Restoring catalog in the background...',
      );
      _restorePersistedCatalog();
      unawaited(_loadTaggingMode());
      unawaited(_loadCollapseVersions());
      // The MCP's model tools ask the running app rather than restating its
      // texture and rig logic, so the bridge is up for as long as the window
      // is. Not in tests: binding a port is not a widget test's business.
      AtlasBridge.instance.bindCatalog(() => assets);
      unawaited(AtlasBridge.instance.start());
      UiStallWatchdog.start();
      unawaited(_loadTaggedCounts());
    } else {
      loadingPersisted = false;
    }
  }

  AssetItem? _assetById(String id) {
    for (final asset in assets) {
      if (asset.id == id) return asset;
    }
    return null;
  }

  void _seedHistoryWithActive() {
    _assetHistory.clear();
    if (active == null) {
      _assetHistoryIndex = -1;
      return;
    }
    _assetHistory.add(active!.id);
    _assetHistoryIndex = 0;
  }

  void _pruneHistoryToVisibleAssets() {
    if (_assetHistory.isEmpty) {
      _assetHistoryIndex = -1;
      return;
    }

    final activeHistoryId =
        _assetHistoryIndex >= 0 && _assetHistoryIndex < _assetHistory.length
        ? _assetHistory[_assetHistoryIndex]
        : null;
    final validAssetIds = assets.map((asset) => asset.id).toSet();
    _assetHistory.removeWhere((id) => !validAssetIds.contains(id));

    if (_assetHistory.isEmpty) {
      _assetHistoryIndex = -1;
      active = assets.isEmpty ? null : assets.first;
      if (active != null) {
        _assetHistory.add(active!.id);
        _assetHistoryIndex = 0;
      }
      return;
    }

    if (activeHistoryId != null) {
      final nextIndex = _assetHistory.indexOf(activeHistoryId);
      if (nextIndex >= 0) {
        _assetHistoryIndex = nextIndex;
      } else {
        _assetHistoryIndex = _assetHistory.length - 1;
      }
    } else {
      _assetHistoryIndex = _assetHistory.length - 1;
    }

    final historyAsset = _assetById(_assetHistory[_assetHistoryIndex]);
    if (historyAsset != null) {
      active = historyAsset;
    }
  }

  void _activateAsset(AssetItem asset, {bool addToHistory = true}) {
    // The preview is about to import this file regardless, so the
    // classification is nearly free here.
    _scheduleModelKindClassification([asset]);
    if (asset.type == 'model') {
      unawaited(_recordTexturesUsedBy(asset));
    }
    setState(() {
      active = asset;
      if (!addToHistory) return;

      if (_assetHistoryIndex >= 0 &&
          _assetHistoryIndex < _assetHistory.length - 1) {
        _assetHistory.removeRange(_assetHistoryIndex + 1, _assetHistory.length);
      }
      if (_assetHistory.isNotEmpty && _assetHistory.last == asset.id) {
        _assetHistoryIndex = _assetHistory.length - 1;
        return;
      }
      _assetHistory.add(asset.id);
      _assetHistoryIndex = _assetHistory.length - 1;
    });
  }

  void _goBackHistory() {
    if (!canGoBackInHistory) return;
    final nextIndex = _assetHistoryIndex - 1;
    final next = _assetById(_assetHistory[nextIndex]);
    if (next == null) return;
    setState(() {
      _assetHistoryIndex = nextIndex;
      active = next;
    });
  }

  void _goForwardHistory() {
    if (!canGoForwardInHistory) return;
    final nextIndex = _assetHistoryIndex + 1;
    final next = _assetById(_assetHistory[nextIndex]);
    if (next == null) return;
    setState(() {
      _assetHistoryIndex = nextIndex;
      active = next;
    });
  }

  /// Rebuilt only when the catalog changes: walking 48k paths on every
  /// rebuild would be pure waste.
  List<FolderNode> get folderRoots {
    if (_folderRootsCache == null || _folderRootsRevision != catalogRevision) {
      _folderRootsCache = buildFolderTree(assets);
      _folderRootsRevision = catalogRevision;
    }
    return _folderRootsCache!;
  }

  /// The catalog in display order, sorted once per (catalog, sort mode).
  /// Filtering a sorted list yields a sorted list, so searching no longer has
  /// to re-sort tens of thousands of assets on every keystroke.
  List<AssetItem> get sortedAssets {
    // The epoch is in the key only for the one mode whose order can change
    // without the catalog changing. The other three things that bump it --
    // a classification result, a texture validation, ignoring an asset --
    // change what the list *shows*, not the order it is in, and re-sorting
    // for them cost 6.7 s of frozen window each time one landed.
    final epoch = sortMode == AssetSortMode.type ? '$_listEpoch' : '';
    final key = '$catalogRevision|${sortMode.name}|$epoch';
    if (_sortedCache == null || _sortedCacheKey != key) {
      _sortedCache = sortAssets(assets, sortMode);
      _sortedCacheKey = key;
    }
    return _sortedCache!;
  }

  /// Everything the current filters allow, ignoring the search box.
  ///
  /// The denominator the count shows: "12 / 300" against the chosen type
  /// answers a question you might have, while "12 / 26000" does not. Cached
  /// separately from [filteredAssets] because both are wanted on every build,
  /// and sharing one cache would miss on each in turn.
  List<AssetItem> get filterableAssets => _assetsMatching(
    query: '',
    cache: _unqueriedCache,
    cachedKey: _unqueriedCacheKey,
    store: _storeUnqueried,
  ).rows;

  List<AssetItem> get filteredAssets => _matchingFiltered.rows;

  /// The other copies of a shown row, where it stands for more than one.
  /// Empty while collapsing is off, because then every file has its own row.
  Map<String, List<AssetItem>> get versionMembers =>
      _matchingFiltered.membersById;

  CollapsedAssets get _matchingFiltered => _assetsMatching(
    query: query,
    cache: _filteredCache,
    cachedKey: _filteredCacheKey,
    store: _storeFiltered,
  );

  AssetListView? _unqueriedCache;
  String? _unqueriedCacheKey;
  void _storeUnqueried(AssetListView value, String key) {
    _unqueriedCache = value;
    _unqueriedCacheKey = key;
  }

  void _storeFiltered(AssetListView value, String key) {
    _filteredCache = value;
    _filteredCacheKey = key;
  }

  /// What a derived list is valid for: everything the predicate reads that
  /// is not a field of the asset it is reading.
  String _cacheKeyFor(String query) => [
    query.trim().toLowerCase(),
    typeFilter,
    rigFilter,
    AnimationCharacter.instance.rigFamily ?? '',
    AnimationCharacter.instance.rigSignature ?? '',
    // The character's own path, because an unnamed rig is matched by the
    // container it shipped in rather than by its family name.
    AnimationCharacter.instance.path.value ?? '',
    modelTextureFilter,
    hideIgnored,
    hideZipAssets,
    collapseVersions,
    folderFilter ?? '',
    sortMode.name,
    catalogRevision,
    _listEpoch,
  ].join('|');

  /// The membership test for the filters as they stand.
  ///
  /// Built here and nowhere else, so the whole-catalog pass and anything
  /// that asks the same question of a single asset cannot answer it
  /// differently.
  AssetFilterPass _filterPassFor(String query) => AssetFilterPass.build(
    query: query,
    typeFilter: typeFilter,
    rigFilter: rigFilter,
    modelTextureFilter: modelTextureFilter,
    hideIgnored: hideIgnored,
    hideZipAssets: hideZipAssets,
    folderFilter: folderFilter,
    characterRig: AnimationCharacter.instance.rigFamily,
    characterSignature: AnimationCharacter.instance.rigSignature,
    // The character's own path, because an unnamed rig is matched by the
    // container it shipped in rather than by its family name.
    characterPath: AnimationCharacter.instance.path.value,
    catalog: assets,
    ordered: sortedAssets,
    rigBonesBySignature: rigBonesBySignature,
    modelHasValidTextures: modelHasValidTextures,
    onNeedsModelKind: (asset) => _scheduleModelKindClassification([asset]),
    onNeedsTextureValidation: (asset) =>
        _scheduleModelTextureValidation([asset]),
  );

  CollapsedAssets _assetsMatching({
    required String query,
    required AssetListView? cache,
    required String? cachedKey,
    required void Function(AssetListView, String) store,
  }) {
    final cacheKey = _cacheKeyFor(query);
    if (cache != null && cachedKey == cacheKey) return cache.collapsed;

    final view = AssetListView.derive(
      ordered: sortedAssets,
      pass: _filterPassFor(query),
      collapse: collapseVersions,
      // Lazily, because the index is a walk of the catalog and only a patch
      // of a collapsed list ever needs it.
      groupFor: (twinKey) => twinIndexFor(assets).groupFor(twinKey),
    );
    store(view, cacheKey);
    return view.collapsed;
  }

  /// Patches the derived lists for assets whose own fields changed, rather
  /// than throwing the lists away.
  ///
  /// Returns false when it cannot, and the caller falls back to
  /// [_invalidateAssetViews]. Both lists move together or neither does: a
  /// half-patched pair would show a count that does not match its rows.
  bool _applyAssetChanges(Iterable<AssetItem> changed) {
    if (changed.isEmpty) return true;
    // In `type` sort mode the order itself is derived from effectiveType,
    // which a classification changes, so what has to be rebuilt there is the
    // sorted list and not just the rows drawn from it.
    if (sortMode == AssetSortMode.type) return false;
    final filtered = _filteredCache;
    final unqueried = _unqueriedCache;
    if (filtered == null || unqueried == null) return false;
    if (_filteredCacheKey != _cacheKeyFor(query)) return false;
    if (_unqueriedCacheKey != _cacheKeyFor('')) return false;
    if (!filtered.canApply(changed) || !unqueried.canApply(changed)) {
      return false;
    }
    // Rebuilt rather than kept, because a classification resets the rig
    // index and a pass holding the old one would answer with it.
    final applied = filtered.applyChanges(changed, _filterPassFor(query));
    return unqueried.applyChanges(changed, _filterPassFor('')) && applied;
  }

  /// Invalidate the memoised list after a change that filtering depends on.
  void _invalidateAssetViews() {
    _listEpoch += 1;
  }

  void _scheduleModelTextureValidation([Iterable<AssetItem>? subset]) {
    if (modelTextureFilter == 'all') return;
    final models = (subset ?? assets).where(
      (asset) =>
          asset.type == 'model' &&
          !(hideZipAssets && isZipVirtualPath(asset.path)),
    );
    for (final asset in models) {
      if (modelHasValidTextures.containsKey(asset.id)) continue;
      if (_modelValidationInFlight.contains(asset.id)) continue;
      _modelValidationInFlight.add(asset.id);
      _modelValidationQueue.add(asset);
    }
    unawaited(_processModelValidationQueue());
  }

  /// Classifying an FBX means reading it, so this is deliberately lazy:
  /// assets are classified when something needs the answer, and the result is
  /// persisted so it is paid for once.
  void _scheduleModelKindClassification(Iterable<AssetItem> subset) {
    final pending = <AssetItem>[];
    for (final asset in subset) {
      if (asset.ext != 'fbx') continue;
      // Either fact missing is reason enough to probe. A catalog written
      // before the rig column existed holds a kind and no rig, and skipping on
      // kind alone left those files permanently unclassified.
      if (asset.modelKind != null && asset.rigFamily != null) continue;
      if (!_modelKindInFlight.add(asset.id)) continue;
      pending.add(asset);
    }
    if (pending.isEmpty) return;
    _modelKindQueue.addAll(pending);
    unawaited(_processModelKindQueue());
  }

  /// Runs classification on worker isolates, several at a time, folding the
  /// answers back in chunks.
  ///
  /// Inflating archive entries is genuine CPU work; doing it inline made the
  /// UI stutter, and applying one result at a time invalidated the filtered
  /// list once per file.
  Future<void> _processModelKindQueue() async {
    if (_processingModelKindQueue) return;
    _processingModelKindQueue = true;

    final helper = meshImporterPath();
    if (!File(helper).existsSync()) {
      _processingModelKindQueue = false;
      _modelKindQueue.clear();
      _modelKindInFlight.clear();
      return;
    }

    while (_modelKindQueue.isNotEmpty) {
      final pending = _modelKindQueue.toList();
      _modelKindQueue.clear();

      final chunks = buildFbxClassifyChunks(
        assets: pending,
        helperPath: helper,
      );
      final total = pending.length;
      var completed = 0;
      var nextChunk = 0;
      var failedChunks = 0;

      Future<void> worker() async {
        while (nextChunk < chunks.length) {
          final chunk = chunks[nextChunk++];
          Map<String, String> kinds;
          try {
            kinds = await runFbxClassifyChunk(chunk);
          } catch (error, stack) {
            // A failure here is ours, not the files'. Recording 'unreadable'
            // would bake a bug into the catalog as a verdict about 400 assets,
            // which is exactly what happened once already: leave them
            // unclassified so a later pass retries them, and say so.
            fbxLog('Classify chunk failed (${chunk.length} assets): $error');
            fbxLog('$stack');
            for (final id in chunk.assetIds) {
              _modelKindInFlight.remove(id);
            }
            failedChunks += 1;
            completed += chunk.length;
            continue;
          }
          completed += chunk.length;
          if (!mounted) return;
          _applyModelKinds(kinds, completed: completed, total: total);
        }
      }

      await Future.wait([
        for (var i = 0; i < _classificationWorkerCount; i += 1) worker(),
      ]);
      _classificationFailures += failedChunks;
      if (!mounted) break;
    }

    _processingModelKindQueue = false;
    if (!mounted) return;
    setState(() {
      status = _classificationFailures > 0
          ? ScanStatus(
              'Classification finished with errors',
              '$_modelKindClassified read, '
                  '$_classificationFailures chunks failed - see '
                  'logs/asset_atlas_fbx.log',
            )
          : ScanStatus(
              'Classification complete',
              '$_modelKindClassified FBX files read',
            );
    });
  }

  /// One rebuild and one database write per chunk, not per asset.
  void _applyModelKinds(
    Map<String, String> kinds, {
    required int completed,
    required int total,
  }) {
    if (kinds.isEmpty) return;
    final byId = {for (final asset in assets) asset.id: asset};
    final classified = <AssetItem>[];
    for (final entry in kinds.entries) {
      final decoded = FbxClassification.decode(entry.value);
      final asset = byId[entry.key];
      if (asset != null) {
        asset.modelKind = decoded.kind;
        asset.rigFamily = decoded.rig;
        asset.rigSignature = decoded.signature;
        classified.add(asset);
      }
      final signature = decoded.signature;
      if (signature != null && decoded.bones.isNotEmpty) {
        rigBonesBySignature.putIfAbsent(signature, () => decoded.bones);
      }
      _modelKindInFlight.remove(entry.key);
    }
    // The catalog list is the same object with changed items in it, so the
    // index's generation key has not moved. Drop it by hand or a newly
    // classified rig would not appear in anyone's list until a rescan.
    resetRigIndex();
    _modelKindClassified += kinds.length;

    setState(() {
      _applyOrInvalidate(classified);
      status = ScanStatus(
        'Classifying FBX content',
        '$completed of $total read',
      );
    });

    _persistInBackground(() => db.updateAssetModelKinds(kinds));
  }

  Future<void> _processModelValidationQueue() async {
    if (_processingModelValidationQueue) return;
    _processingModelValidationQueue = true;
    while (_modelValidationQueue.isNotEmpty) {
      // A few at a time: each FBX validation is a subprocess plus a parse, and
      // strictly serial made the filter feel frozen on large catalogs.
      final batch = <AssetItem>[];
      while (batch.length < _maxConcurrentModelValidations &&
          _modelValidationQueue.isNotEmpty) {
        batch.add(_modelValidationQueue.removeFirst());
      }
      await Future.wait(batch.map(_validateModelTexture));
      if (!mounted) break;
    }
    _processingModelValidationQueue = false;
  }

  Future<void> _validateModelTexture(AssetItem asset) async {
    // Already answered by an earlier pass.
    if (modelHasValidTextures.containsKey(asset.id)) {
      _modelValidationInFlight.remove(asset.id);
      return;
    }

    var hasValidTexture = false;
    try {
      if (asset.ext == 'fbx') {
        final entries = await loadModelTextureReferenceEntries(asset, assets);
        hasValidTexture = entries.any((entry) => entry.resolved);
      } else {
        hasValidTexture = findNearbyTextures(asset, assets).isNotEmpty;
      }
    } catch (_) {
      hasValidTexture = false;
    }

    if (mounted) {
      // The verdict lands at once; the redraw it implies is collected with
      // the rest of the sweep's. One refresh per verdict meant a filter pass
      // and a collapse over the whole catalog per file, which is what pinned
      // the UI thread for 46 minutes with the texture filter on.
      modelHasValidTextures[asset.id] = hasValidTexture;
      _pendingListChanges.add(asset);
      _listRefresh.request();
    }
    _modelValidationInFlight.remove(asset.id);
  }

  @override
  void dispose() {
    _activeScan?.cancel();
    _searchDebounce.cancel();
    _folderFilterDebounce.cancel();
    searchController.dispose();
    folderFilterController.dispose();
    unawaited(AtlasBridge.instance.stop());
    UiStallWatchdog.stop();
    _listRefresh.cancel();
    super.dispose();
  }

  Future<void> _restorePersistedCatalog() async {
    try {
      final snapshot = await db.loadCatalog();
      if (!mounted) return;
      // Before the list is built from it: the chosen character's stored rig
      // family may predate a change to the rig rules, and the filter reads
      // that copy rather than the column.
      await AnimationCharacter.instance.refreshRigFrom(snapshot.assets);
      if (!mounted) return;
      // A catalog saved before a rule change is missing whatever the change
      // added -- Unreal files, most recently -- and would otherwise report
      // "0" as if that were the truth about the library. Saying so is the
      // least the app can do; the rescan is the user's to start.
      final rules = int.tryParse(await db.readSetting(catalogRulesKey) ?? '');
      final stale =
          snapshot.assets.isNotEmpty &&
          (rules == null || rules < scanRulesVersion);
      if (!mounted) return;
      setState(() {
        catalogRulesStale = stale;
        sourceRoots
          ..clear()
          ..addAll(snapshot.sourceRoots);
        assets
          ..clear()
          ..addAll(snapshot.assets);
        rigBonesBySignature
          ..clear()
          ..addAll(snapshot.rigBones);
        resetRigIndex();
        resetTwinIndex();
        modelHasValidTextures.clear();
        MeshLoadCache.clear();
        ModelThumbnailCache.clear();
        catalogRevision += 1;
        active = assets.isNotEmpty ? assets.first : null;
        _seedHistoryWithActive();
        loadingPersisted = false;
        if (assets.isNotEmpty) {
          status = ScanStatus(
            'Catalog restored',
            '${assets.length} assets loaded from local database',
          );
        } else {
          status = const ScanStatus('Ready', 'Choose a folder to catalog.');
        }
      });
      // Here rather than in initState: tagging needs the catalog, and
      // before the restore finishes there is nothing to render.
      if (widget.options.tagAll &&
          widget.enablePersistence &&
          assets.isNotEmpty) {
        unawaited(_startVisualTagging(const TagScope()));
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        loadingPersisted = false;
        status = ScanStatus('Persistence unavailable', error.toString());
      });
    }
  }

  Future<void> _persistCatalog() async {
    if (!widget.enablePersistence) return;
    await db.saveCatalog(assets: assets, sourceRoots: sourceRoots.toList());
    // A catalog written now was scanned under the current rules; a stale
    // banner, if one was up, comes down with the next restore.
    await db.writeSetting(catalogRulesKey, '$scanRulesVersion');
    if (mounted) setState(() => catalogRulesStale = false);
  }

  /// Runs a persistence call without blocking the caller, but surfaces a
  /// failure instead of letting it vanish into an unawaited future.
  void _persistInBackground(Future<void> Function() work) {
    if (!widget.enablePersistence) return;
    unawaited(
      work().catchError((Object error) {
        if (!mounted) return;
        setState(() {
          status = ScanStatus('Save failed', error.toString());
        });
      }),
    );
  }

  Future<void> saveProjectSnapshot() async {
    if (!widget.enablePersistence) {
      setState(() {
        status = const ScanStatus(
          'Projects unavailable',
          'Persistence is disabled for this session.',
        );
      });
      return;
    }

    final controller = TextEditingController(text: activeProjectName ?? '');
    final projectName = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Save Project Snapshot'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Project name',
            hintText: 'Example: Jury_Rigs main pass',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    controller.dispose();

    if (!mounted || projectName == null || projectName.isEmpty) return;

    final existing = await db.findProjectByName(projectName);
    if (!mounted) return;

    final canRenameActiveProject =
        activeProjectId != null && existing?.id == activeProjectId;
    if (existing != null && !canRenameActiveProject) {
      setState(() {
        status = const ScanStatus(
          'Project name already exists',
          'Use a different name or load/update the existing project.',
        );
      });
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final rootPath = sourceRoots.isEmpty ? null : sourceRoots.first;
    final shouldUpdate = activeProjectId != null;
    final projectId = shouldUpdate
        ? activeProjectId!
        : await db.saveProject(
            name: projectName,
            rootPath: rootPath,
            createdMs: now,
          );
    if (shouldUpdate) {
      await db.updateProject(
        projectId: projectId,
        name: projectName,
        rootPath: rootPath,
      );
    }
    await db.replaceProjectAssetIds(
      projectId: projectId,
      assetIds: selectedIds.toList(),
    );

    if (!mounted) return;
    setState(() {
      activeProjectId = projectId;
      activeProjectName = projectName;
      status = ScanStatus(
        shouldUpdate ? 'Project updated' : 'Project saved',
        '$projectName (${selectedIds.length} selected assets)',
      );
    });
  }

  Future<void> loadProjectSnapshot() async {
    if (!widget.enablePersistence) {
      setState(() {
        status = const ScanStatus(
          'Projects unavailable',
          'Persistence is disabled for this session.',
        );
      });
      return;
    }

    while (mounted) {
      final projects = await db.listProjects();
      if (!mounted) return;
      if (projects.isEmpty) {
        setState(() {
          status = const ScanStatus('No projects', 'Save a project first.');
          activeProjectId = null;
          activeProjectName = null;
        });
        return;
      }

      final result = await showDialog<_ProjectDialogResult>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Load Project Snapshot'),
          content: SizedBox(
            width: 560,
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: projects.length,
              itemBuilder: (context, index) {
                final project = projects[index];
                final isActive = project.id == activeProjectId;
                return ListTile(
                  title: Text(project.name),
                  subtitle: Text(
                    project.rootPath == null
                        ? 'No root path'
                        : 'Root: ${project.rootPath}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  leading: isActive
                      ? const Icon(Icons.radio_button_checked)
                      : const Icon(Icons.bookmark_border),
                  onTap: () {
                    Navigator.of(context).pop(
                      _ProjectDialogResult(
                        action: _ProjectDialogAction.load,
                        project: project,
                      ),
                    );
                  },
                  trailing: Wrap(
                    spacing: 2,
                    children: [
                      IconButton(
                        tooltip: 'Rename project',
                        onPressed: () {
                          Navigator.of(context).pop(
                            _ProjectDialogResult(
                              action: _ProjectDialogAction.rename,
                              project: project,
                            ),
                          );
                        },
                        icon: const Icon(Icons.drive_file_rename_outline),
                      ),
                      IconButton(
                        tooltip: 'Delete project',
                        onPressed: () {
                          Navigator.of(context).pop(
                            _ProjectDialogResult(
                              action: _ProjectDialogAction.delete,
                              project: project,
                            ),
                          );
                        },
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'),
            ),
          ],
        ),
      );

      if (!mounted || result == null) return;
      if (result.action == _ProjectDialogAction.rename) {
        await _renameProject(result.project);
        continue;
      }
      if (result.action == _ProjectDialogAction.delete) {
        await _deleteProject(result.project);
        continue;
      }

      final loadedAssetIds = await db.loadProjectAssetIds(result.project.id);
      if (!mounted) return;
      setState(() {
        selectedIds
          ..clear()
          ..addAll(
            loadedAssetIds.where((id) => assets.any((asset) => asset.id == id)),
          );
        activeProjectId = result.project.id;
        activeProjectName = result.project.name;
        status = ScanStatus(
          'Project loaded',
          '${result.project.name} (${selectedIds.length} selected assets)',
        );
      });
      return;
    }
  }

  Future<void> _renameProject(PersistedProject project) async {
    final controller = TextEditingController(text: project.name);
    final newName = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Rename Project'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Project name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(controller.text.trim()),
            child: const Text('Rename'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted ||
        newName == null ||
        newName.isEmpty ||
        newName == project.name) {
      return;
    }

    final duplicate = await db.findProjectByName(newName);
    if (!mounted) return;
    if (duplicate != null && duplicate.id != project.id) {
      setState(() {
        status = const ScanStatus(
          'Project name already exists',
          'Use a unique name before renaming.',
        );
      });
      return;
    }

    await db.updateProject(
      projectId: project.id,
      name: newName,
      rootPath: project.rootPath,
    );
    if (!mounted) return;
    setState(() {
      if (activeProjectId == project.id) {
        activeProjectName = newName;
      }
      status = ScanStatus('Project renamed', '$newName updated successfully.');
    });
  }

  Future<void> _deleteProject(PersistedProject project) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Project'),
        content: Text('Delete ${project.name}? This removes saved membership.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;

    await db.deleteProject(project.id);
    if (!mounted) return;
    setState(() {
      if (activeProjectId == project.id) {
        activeProjectId = null;
        activeProjectName = null;
      }
      status = ScanStatus('Project deleted', '${project.name} removed.');
    });
  }

  void cancelScan() {
    _activeScan?.cancel();
  }

  Future<void> chooseAndScan() async {
    final selectedPath = await FilePicker.getDirectoryPath(
      dialogTitle: 'Choose asset folder',
    );
    if (selectedPath == null) return;
    await scanFolder(selectedPath);
  }

  Future<void> scanJuryRigs() async {
    const path = r'W:\GameDevProjects\Jury_Rigs';
    if (!Directory(path).existsSync()) {
      setState(() {
        status = const ScanStatus('Jury_Rigs not found', path);
      });
      return;
    }
    await scanFolder(path);
  }

  /// Walk a folder and fold the result into the catalog.
  ///
  /// `force` re-derives every classification instead of carrying the ones
  /// whose files have not changed. For when the derivation changed, not the
  /// files.
  Future<void> scanFolder(String rootPath, {bool force = false}) async {
    if (scanning) return;
    setState(() {
      scanning = true;
      status = ScanStatus('Scanning', rootPath);
    });

    // Off the UI isolate: this walks a whole tree and inflates every archive
    // it meets, which used to lock the window for the duration.
    final handle = await startFolderScan(
      rootPath,
      onStatus: (next) {
        if (!mounted) return;
        setState(() => status = next);
      },
    );
    _activeScan = handle;

    final ScanResult result;
    try {
      result = await handle.result;
    } on ScanCancelledException {
      if (!mounted) return;
      setState(() {
        scanning = false;
        _activeScan = null;
        status = ScanStatus('Scan cancelled', rootPath);
      });
      return;
    } catch (error) {
      if (!mounted) return;
      setState(() {
        scanning = false;
        _activeScan = null;
        status = ScanStatus('Scan failed', error.toString());
      });
      return;
    }

    if (!mounted) return;
    CarryTally carried = const CarryTally(unchanged: 0, changed: 0, added: 0);
    setState(() {
      _activeScan = null;
      sourceRoots.add(rootPath);
      // What a file *is* does not change because the folder was walked
      // again. Classification is an importer run per FBX -- 34,801 of them
      // in this library -- and the first rescan after it landed threw every
      // one away, which emptied the Character and Animation filters until
      // the whole lot had been probed a second time. Ids are content
      // independent, so the answers carry across by id -- but only for the
      // files that have not changed, or the catalog would be repeating
      // something that was true of a different file.
      final remembered = <String, AssetItem>{
        for (final asset in assets)
          if (asset.sourceRoot == rootPath) asset.id: asset,
      };
      carried = tallyCarry(result.assets, remembered, force: force);
      assets.removeWhere((asset) => asset.sourceRoot == rootPath);
      assets.addAll(
        carryClassification(result.assets, remembered, force: force),
      );
      MeshLoadCache.clear();
      ModelThumbnailCache.clear();
      catalogRevision += 1;
      modelHasValidTextures.removeWhere(
        (assetId, _) => !assets.any((asset) => asset.id == assetId),
      );
      _modelValidationInFlight.removeWhere(
        (assetId) => !assets.any((asset) => asset.id == assetId),
      );
      _modelValidationQueue.removeWhere(
        (asset) => !assets.any((existing) => existing.id == asset.id),
      );
      active = result.assets.isNotEmpty ? result.assets.first : active;
      _pruneHistoryToVisibleAssets();
      scanning = false;
      status = ScanStatus(
        force ? 'Rescan complete (forced)' : 'Scan complete',
        '${result.assets.length} cataloged (${carried.summary}), '
            '${result.skippedUnsupported} skipped, '
            '${result.skippedBinaryObj} binary OBJ ignored',
      );
    });
    if (modelTextureFilter != 'all') {
      _scheduleModelTextureValidation(result.assets);
    }
    await _persistCatalog();
    // Directive: point Atlas at a folder and the tagging queues itself.
    // Only for a folder with something new in it, so a rescan that changed
    // nothing does not start an hours-long job unasked.
    if (carried.added > 0 && widget.enablePersistence) {
      unawaited(_startVisualTagging(TagScope(folder: rootPath)));
    }
  }

  void removeSource(String rootPath) {
    setState(() {
      sourceRoots.remove(rootPath);
      assets.removeWhere((asset) => asset.sourceRoot == rootPath);
      MeshLoadCache.clear();
      ModelThumbnailCache.clear();
      catalogRevision += 1;
      modelHasValidTextures.removeWhere(
        (assetId, _) => !assets.any((asset) => asset.id == assetId),
      );
      _modelValidationInFlight.removeWhere(
        (assetId) => !assets.any((asset) => asset.id == assetId),
      );
      _modelValidationQueue.removeWhere(
        (asset) => !assets.any((existing) => existing.id == asset.id),
      );
      selectedIds.removeWhere((id) => !assets.any((asset) => asset.id == id));
      if (active?.sourceRoot == rootPath) {
        active = assets.isEmpty ? null : assets.first;
      }
      _pruneHistoryToVisibleAssets();
    });
    _persistInBackground(() => db.deleteAssetsForSourceRoot(rootPath));
  }

  Future<void> copySelected() async {
    final selected = assets
        .where((asset) => selectedIds.contains(asset.id))
        .toList();
    if (selected.isEmpty) return;
    final target = await FilePicker.getDirectoryPath(
      dialogTitle: 'Choose target folder',
    );
    if (target == null) return;

    try {
      final report = await copyAssetsToTarget(selected, target);
      if (!mounted) return;
      setState(() {
        status = ScanStatus(
          report.failedCount > 0 ? 'Copied with errors' : 'Copied assets',
          '${report.summaryLine} · target: $target',
        );
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        status = ScanStatus('Copy failed', error.toString());
      });
    }
  }

  /// Arrow keys walk the visible list, so you can flick through candidates
  /// without moving the mouse back to the list for every one.
  void _stepActiveAsset(int delta) {
    final visible = filteredAssets;
    if (visible.isEmpty) return;
    final currentIndex = active == null
        ? -1
        : visible.indexWhere((asset) => asset.id == active!.id);
    final nextIndex = currentIndex < 0
        ? (delta > 0 ? 0 : visible.length - 1)
        : (currentIndex + delta).clamp(0, visible.length - 1);
    if (nextIndex == currentIndex) return;
    _activateAsset(visible[nextIndex]);
  }

  /// Filters once typing stops, not once per character.
  ///
  /// The pass this starts costs 485 ms over the catalog, plus 198 ms to
  /// collapse, and it runs on the UI thread -- so one started mid-word
  /// blocks the keystrokes that follow it. See [typingPauseMs].
  void _onSearchChanged(String value) {
    if (value.isEmpty) {
      // Nothing to wait for: an empty query is the list the box showed
      // before anything was typed, and that pass is still cached.
      _searchDebounce.runNow(() => setState(() => query = ''));
      return;
    }
    _searchDebounce.run(() {
      if (!mounted) return;
      setState(() => query = value);
    });
  }

  /// The folder box filters a tree of 20,655 folders, walked and rebuilt
  /// per keystroke. Same treatment, and its own timer: a keystroke in one
  /// box must not cancel the pass the other box is waiting on.
  void _onFolderFilterChanged(String value) {
    if (value.isEmpty) {
      _folderFilterDebounce.runNow(
        () => setState(() => folderTreeFilter = ''),
      );
      return;
    }
    _folderFilterDebounce.run(() {
      if (!mounted) return;
      setState(() => folderTreeFilter = value);
    });
  }

  /// Marks the images a model actually uses, so they show as textures.
  ///
  /// Only what the model itself resolved counts: a folder name is a guess,
  /// this is evidence.
  Future<void> _recordTexturesUsedBy(AssetItem model) async {
    try {
      final mesh = await MeshLoadCache.load(model, allAssets: assets);
      final used = <String>{
        for (final material in mesh.materials)
          for (final path in material.resolvedTextures) normalizePathKey(path),
      };
      if (used.isEmpty) return;

      final newlyMarked = <String>[];
      final marked = <AssetItem>[];
      for (final asset in assets) {
        if (asset.referencedByModel) continue;
        if (used.contains(normalizePathKey(asset.path))) {
          asset.referencedByModel = true;
          newlyMarked.add(asset.id);
          marked.add(asset);
        }
      }
      if (newlyMarked.isEmpty || !mounted) return;
      setState(() => _applyOrInvalidate(marked));
      _persistInBackground(() => db.markAssetsReferencedByModel(newlyMarked));
    } catch (_) {
      // A model that will not import tells us nothing about textures.
    }
  }

  void _selectAll(List<AssetItem> visible) {
    setState(() {
      selectedIds.addAll(visible.map((asset) => asset.id));
    });
  }

  void _clearSelection() {
    setState(() {
      selectedIds.clear();
      _lastSelectionAnchorId = null;
    });
  }

  /// Shift-click extends from the last clicked row, the way every file browser
  /// behaves. Without it, selecting a run of assets means one click each.
  void _selectWithRange(AssetItem asset, bool selected, {bool range = false}) {
    final visible = filteredAssets;
    if (range && _lastSelectionAnchorId != null) {
      final anchorIndex = visible.indexWhere(
        (item) => item.id == _lastSelectionAnchorId,
      );
      final targetIndex = visible.indexWhere((item) => item.id == asset.id);
      if (anchorIndex >= 0 && targetIndex >= 0) {
        final start = math.min(anchorIndex, targetIndex);
        final end = math.max(anchorIndex, targetIndex);
        setState(() {
          for (var i = start; i <= end; i += 1) {
            if (selected) {
              selectedIds.add(visible[i].id);
            } else {
              selectedIds.remove(visible[i].id);
            }
          }
        });
        return;
      }
    }
    _lastSelectionAnchorId = asset.id;
    toggleSelected(asset, selected);
  }

  void toggleSelected(AssetItem asset, bool selected) {
    setState(() {
      if (selected) {
        selectedIds.add(asset.id);
      } else {
        selectedIds.remove(asset.id);
      }
    });
  }

  void setIgnored(AssetItem asset, bool ignored) {
    final changed = <AssetItem>[];
    setState(() {
      final selected = selectedIds.contains(asset.id)
          ? assets.where((item) => selectedIds.contains(item.id))
          : [asset];
      for (final item in selected) {
        item.ignored = ignored;
        changed.add(item);
      }
      _applyOrInvalidate(changed);
    });
    // One UPDATE per changed asset, not a rewrite of the whole catalog.
    _persistInBackground(() async {
      for (final item in changed) {
        await db.updateAssetIgnored(assetId: item.id, ignored: item.ignored);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final visible = filteredAssets;
    // FBX files nothing has read yet, so the animation count is a lower bound.
    final unclassifiedFbxCount = assets
        .where(
          (asset) =>
              asset.ext == 'fbx' &&
              (asset.modelKind == null || asset.rigFamily == null),
        )
        .length;
    final counts = {
      'all': assets.length,
      'image': assets.where((asset) => asset.effectiveType == 'image').length,
      'texture': assets
          .where((asset) => asset.effectiveType == 'texture')
          .length,
      'model': assets.where((asset) => asset.effectiveType == 'model').length,
      'character': assets.where(assetIsCharacterModel).length,
      'animation': assets
          .where((asset) => asset.effectiveType == 'animation')
          .length,
      'audio': assets.where((asset) => asset.effectiveType == 'audio').length,
      'unreal': assets
          .where((asset) => asset.effectiveType == 'unreal')
          .length,
    };

    return Scaffold(
      body: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
              _stepActiveAsset(1),
          const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
              _stepActiveAsset(-1),
        },
        child: Focus(
          autofocus: true,
          child: Column(
            children: [
              HeaderBar(
                scanning: scanning,
                status: status,
                canGoBack: canGoBackInHistory,
                canGoForward: canGoForwardInHistory,
                onScan: chooseAndScan,
                onCancelScan: cancelScan,
                onSaveProject: saveProjectSnapshot,
                onLoadProject: loadProjectSnapshot,
                onCopySelected: copySelected,
                onGoBack: _goBackHistory,
                onGoForward: _goForwardHistory,
                selectedCount: selectedIds.length,
              ),
              Expanded(
                child: Row(
                  children: [
                    FilterPanel(
                      width: filterPanelWidth,
                      counts: counts,
                      unclassifiedFbxCount: unclassifiedFbxCount,
                      typeFilter: typeFilter,
                      rigFilter: rigFilter,
                      characterRig: AnimationCharacter.instance.rigFamily,
                      onRigFilterChanged: (value) =>
                          setState(() => rigFilter = value),
                      modelTextureFilter: modelTextureFilter,
                      hideIgnored: hideIgnored,
                      hideZipAssets: hideZipAssets,
                      collapseVersions: collapseVersions,
                      onCollapseVersionsChanged: (value) =>
                          unawaited(_setCollapseVersions(value)),
                      sourceRoots: sourceRoots.toList()..sort(),
                      folderRoots: folderRoots,
                      selectedFolder: folderFilter,
                      expandedFolders: expandedFolders,
                      onFolderSelected: (value) =>
                          setState(() => folderFilter = value),
                      onFolderExpandToggled: (path) {
                        setState(() {
                          if (!expandedFolders.remove(path)) {
                            expandedFolders.add(path);
                          }
                        });
                      },
                      // Changing the type changes the type and nothing
                      // else. This used to clear the search as well, on the
                      // theory that a query typed against one type means
                      // nothing against the next; the empty-list line in
                      // SearchAndSummary answers that worry without throwing
                      // away what the user typed.
                      onTypeChanged: (value) =>
                          setState(() => typeFilter = value),
                      onModelTextureFilterChanged: (value) {
                        setState(() {
                          modelTextureFilter = value;
                          if (value == 'all') {
                            _modelValidationQueue.clear();
                            _modelValidationInFlight.clear();
                          }
                        });
                        if (value != 'all') {
                          _scheduleModelTextureValidation();
                        }
                      },
                      onHideIgnoredChanged: (value) =>
                          setState(() => hideIgnored = value),
                      onHideZipAssetsChanged: (value) {
                        setState(() {
                          hideZipAssets = value;
                          if (value &&
                              active != null &&
                              isZipVirtualPath(active!.path)) {
                            active = assets
                                .where((asset) => !isZipVirtualPath(asset.path))
                                .firstOrNull;
                            _seedHistoryWithActive();
                          }
                          if (value) {
                            _modelValidationQueue.removeWhere(
                              (asset) => isZipVirtualPath(asset.path),
                            );
                          }
                        });
                      },
                      onRemoveSource: removeSource,
                      folderFilter: folderTreeFilter,
                      folderFilterController: folderFilterController,
                      onFolderFilterChanged: _onFolderFilterChanged,
                      catalogRulesStale: catalogRulesStale,
                      onRescanAll: _rescanAllSources,
                      onForceRescanAll: () =>
                          unawaited(_rescanAllSources(force: true)),
                    ),
                    VerticalResizeHandle(
                      onDrag: (delta) {
                        setState(() {
                          filterPanelWidth = (filterPanelWidth + delta)
                              .clamp(200.0, 520.0)
                              .toDouble();
                        });
                      },
                    ),
                    // The browse list gets its own full-height column: as a bottom
                    // strip it showed a handful of rows out of tens of thousands.
                    SizedBox(
                      width: assetListWidth,
                      child: Column(
                        children: [
                          SearchAndSummary(
                            controller: searchController,
                            visibleCount: visible.length,
                            totalCount: filterableAssets.length,
                            selectedCount: selectedIds.length,
                            sortMode: sortMode,
                            gridMode: gridMode,
                            onChanged: _onSearchChanged,
                            onSortChanged: (value) =>
                                setState(() => sortMode = value),
                            onGridModeChanged: (value) =>
                                setState(() => gridMode = value),
                            onSelectAllVisible: () => _selectAll(visible),
                            onClearSelection: _clearSelection,
                          ),
                          Expanded(
                            child: gridMode
                                ? AssetGrid(
                                    assets: visible,
                                    versionMembers: versionMembers,
                                    active: active,
                                    selectedIds: selectedIds,
                                    onActivate: _activateAsset,
                                    onSelect: _selectWithRange,
                                  )
                                : AssetList(
                                    assets: visible,
                                    versionMembers: versionMembers,
                                    active: active,
                                    selectedIds: selectedIds,
                                    onActivate: _activateAsset,
                                    onSelect: _selectWithRange,
                                    onIgnoredChanged: setIgnored,
                                  ),
                          ),
                        ],
                      ),
                    ),
                    VerticalResizeHandle(
                      onDrag: (delta) {
                        setState(() {
                          // The list is to the left of the handle, so dragging
                          // right widens it. Subtracting sent it the other way.
                          assetListWidth = (assetListWidth + delta)
                              .clamp(280.0, 900.0)
                              .toDouble();
                        });
                      },
                    ),
                    Expanded(
                      child: PreviewPanel(
                        asset: active,
                        allAssets: assets,
                        catalogRevision: catalogRevision,
                        rigBones: rigBonesBySignature,
                        onActivateAsset: _activateAsset,
                      ),
                    ),
                  ],
                ),
              ),
              // Last in the column, so it sits along the bottom edge: a job
              // that runs for hours should be glanceable and never in the
              // way of the thing being looked at.
              VisualTaggingStrip(
                progress: _tagProgress,
                unavailable: _tagUnavailable,
                tagged: _taggedCounts,
                mode: _taggingMode,
                onModeChanged: (mode) => unawaited(_setTaggingMode(mode)),
                onPause: () => _tagQueue?.pause(),
                onResume: () => _tagQueue?.resumeRun(),
                onStop: () => _tagQueue?.stop(),
                onStart: () =>
                    unawaited(_startVisualTagging(const TagScope())),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ListResizeHandle extends StatelessWidget {
  const ListResizeHandle({required this.onDrag, super.key});

  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeUpDown,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onVerticalDragUpdate: (details) => onDrag(details.delta.dy),
        child: Container(
          height: 12,
          decoration: BoxDecoration(
            color: const Color(0xffeef1f6),
            border: Border(
              top: BorderSide(color: Colors.black.withValues(alpha: .08)),
              bottom: BorderSide(color: Colors.black.withValues(alpha: .08)),
            ),
          ),
          child: Center(
            child: Container(
              width: 42,
              height: 3,
              decoration: BoxDecoration(
                color: Colors.black26,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class HeaderBar extends StatelessWidget {
  const HeaderBar({
    required this.scanning,
    required this.status,
    required this.canGoBack,
    required this.canGoForward,
    required this.onScan,
    required this.onCancelScan,
    required this.onSaveProject,
    required this.onLoadProject,
    required this.onCopySelected,
    required this.onGoBack,
    required this.onGoForward,
    required this.selectedCount,
    super.key,
  });

  final bool scanning;
  final ScanStatus status;
  final bool canGoBack;
  final bool canGoForward;
  final VoidCallback onScan;
  final VoidCallback onCancelScan;
  final VoidCallback onSaveProject;
  final VoidCallback onLoadProject;
  final VoidCallback onCopySelected;
  final VoidCallback onGoBack;
  final VoidCallback onGoForward;
  final int selectedCount;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          bottom: BorderSide(color: Colors.black.withValues(alpha: .08)),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final title = _HeaderTitle();
          final statusView = _StatusView(status: status, scanning: scanning);
          final actions = _HeaderActions(
            scanning: scanning,
            canGoBack: canGoBack,
            canGoForward: canGoForward,
            selectedCount: selectedCount,
            onScan: onScan,
            onCancelScan: onCancelScan,
            onSaveProject: onSaveProject,
            onLoadProject: onLoadProject,
            onCopySelected: onCopySelected,
            onGoBack: onGoBack,
            onGoForward: onGoForward,
          );

          if (constraints.maxWidth < 1080) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    title,
                    const SizedBox(width: 18),
                    Expanded(child: statusView),
                  ],
                ),
                const SizedBox(height: 10),
                actions,
              ],
            );
          }

          return Row(
            children: [
              title,
              const SizedBox(width: 24),
              Expanded(child: statusView),
              const SizedBox(width: 14),
              actions,
            ],
          );
        },
      ),
    );
  }
}

class _HeaderTitle extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return const Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.inventory_2_outlined, size: 28),
        SizedBox(width: 12),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Asset Atlas Native · v$appVersion',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            Text(
              'Native scanner and asset browser',
              style: TextStyle(color: Colors.black54),
            ),
          ],
        ),
      ],
    );
  }
}

class _StatusView extends StatelessWidget {
  const _StatusView({required this.status, required this.scanning});

  final ScanStatus status;
  final bool scanning;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(status.label, maxLines: 1, overflow: TextOverflow.ellipsis),
        const SizedBox(height: 4),
        LinearProgressIndicator(value: scanning ? null : 1),
        const SizedBox(height: 4),
        Text(
          status.detail,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: Colors.black54),
        ),
      ],
    );
  }
}

class _HeaderActions extends StatelessWidget {
  const _HeaderActions({
    required this.scanning,
    required this.canGoBack,
    required this.canGoForward,
    required this.selectedCount,
    required this.onScan,
    required this.onCancelScan,
    required this.onSaveProject,
    required this.onLoadProject,
    required this.onCopySelected,
    required this.onGoBack,
    required this.onGoForward,
  });

  final bool scanning;
  final bool canGoBack;
  final bool canGoForward;
  final int selectedCount;
  final VoidCallback onScan;
  final VoidCallback onCancelScan;
  final VoidCallback onSaveProject;
  final VoidCallback onLoadProject;
  final VoidCallback onCopySelected;
  final VoidCallback onGoBack;
  final VoidCallback onGoForward;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        IconButton(
          tooltip: 'Previous asset',
          onPressed: canGoBack ? onGoBack : null,
          icon: const Icon(Icons.arrow_back),
        ),
        IconButton(
          tooltip: 'Next asset',
          onPressed: canGoForward ? onGoForward : null,
          icon: const Icon(Icons.arrow_forward),
        ),
        if (scanning)
          FilledButton.icon(
            onPressed: onCancelScan,
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            icon: const Icon(Icons.stop_circle_outlined),
            label: const Text('Stop scan'),
          )
        else
          FilledButton.icon(
            onPressed: onScan,
            icon: const Icon(Icons.folder_open),
            label: const Text('Scan folder'),
          ),
        OutlinedButton.icon(
          onPressed: scanning ? null : onSaveProject,
          icon: const Icon(Icons.save_outlined),
          label: const Text('Save project'),
        ),
        OutlinedButton.icon(
          onPressed: scanning ? null : onLoadProject,
          icon: const Icon(Icons.bookmarks_outlined),
          label: const Text('Load project'),
        ),
        OutlinedButton.icon(
          onPressed: selectedCount == 0 ? null : onCopySelected,
          icon: const Icon(Icons.copy_all_outlined),
          label: Text('Copy $selectedCount'),
        ),
      ],
    );
  }
}

/// One folder in the browse tree, with the number of assets at or below it.
class FolderNode {
  FolderNode({required this.name, required this.path});

  final String name;

  /// Full prefix as it appears in [AssetItem.relativePath], with no trailing
  /// separator. Filtering is a prefix match on this.
  final String path;

  int assetCount = 0;
  final Map<String, FolderNode> childrenByName = <String, FolderNode>{};

  List<FolderNode> get sortedChildren {
    final children = childrenByName.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return children;
  }
}

/// Builds the folder hierarchy from asset relative paths.
///
/// A flat list of tens of thousands of assets cannot be browsed by location,
/// and search only helps when you already know the name.
List<FolderNode> buildFolderTree(List<AssetItem> assets) {
  final roots = <String, FolderNode>{};
  for (final asset in assets) {
    final segments = asset.relativePath
        .replaceAll('\\', '/')
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .toList();
    if (segments.length < 2) continue; // file sitting directly at the root
    segments.removeLast(); // drop the file name

    var levelMap = roots;
    final walked = <String>[];
    for (final segment in segments) {
      walked.add(segment);
      final node = levelMap.putIfAbsent(
        segment,
        () => FolderNode(name: segment, path: walked.join('/')),
      );
      node.assetCount += 1;
      levelMap = node.childrenByName;
    }
  }
  final sorted = roots.values.toList()
    ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  return sorted;
}

/// True when [relativePath] sits at or below [folderPath].
bool isUnderFolder(String relativePath, String folderPath) {
  if (folderPath.isEmpty) return true;
  final normalized = relativePath.replaceAll('\\', '/');
  return normalized == folderPath || normalized.startsWith('$folderPath/');
}

/// Whether [node] or anything under it has [needle] in its name.
bool folderTreeMatches(FolderNode node, String needle) {
  if (needle.isEmpty) return true;
  if (node.name.toLowerCase().contains(needle)) return true;
  for (final child in node.childrenByName.values) {
    if (folderTreeMatches(child, needle)) return true;
  }
  return false;
}

class FolderTreeView extends StatelessWidget {
  const FolderTreeView({
    required this.roots,
    required this.selectedFolder,
    required this.expandedFolders,
    required this.onSelect,
    required this.onToggleExpanded,
    this.filter = '',
    super.key,
  });

  final List<FolderNode> roots;
  final String? selectedFolder;
  final Set<String> expandedFolders;
  final ValueChanged<String?> onSelect;
  final ValueChanged<String> onToggleExpanded;

  /// Only folders whose name -- or a descendant's -- contains this are shown,
  /// and the path down to each match is held open. Three hundred packs under
  /// one root is a long list to scroll for the one you want.
  final String filter;

  @override
  Widget build(BuildContext context) {
    if (roots.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 6),
        child: Text('No folders yet.', style: TextStyle(color: Colors.black54)),
      );
    }

    final needle = filter.trim().toLowerCase();
    final rows = <Widget>[
      _FolderRow(
        label: 'All folders',
        count: null,
        depth: 0,
        selected: selectedFolder == null,
        expandable: false,
        expanded: false,
        onTap: () => onSelect(null),
        onToggleExpanded: () {},
      ),
      for (final root in roots) ..._buildNode(root, 0, needle),
    ];
    if (needle.isNotEmpty && rows.length == 1) {
      rows.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 6),
          child: Text(
            'No folder has that in its name.',
            style: TextStyle(color: Colors.black54, fontSize: 12),
          ),
        ),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: rows);
  }

  List<Widget> _buildNode(FolderNode node, int depth, String needle) {
    if (!folderTreeMatches(node, needle)) return const [];
    // While filtering, a node is open whenever something under it matches:
    // the point of the filter is to reach the match, not to find it closed.
    final selfMatches =
        needle.isNotEmpty && node.name.toLowerCase().contains(needle);
    final expanded = needle.isEmpty
        ? expandedFolders.contains(node.path)
        : !selfMatches || expandedFolders.contains(node.path);
    return [
      _FolderRow(
        label: node.name,
        count: node.assetCount,
        depth: depth,
        selected: selectedFolder == node.path,
        expandable: node.childrenByName.isNotEmpty,
        expanded: expanded,
        onTap: () => onSelect(node.path),
        onToggleExpanded: () => onToggleExpanded(node.path),
      ),
      if (expanded)
        for (final child in node.sortedChildren)
          ..._buildNode(child, depth + 1, needle),
    ];
  }
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.label,
    required this.count,
    required this.depth,
    required this.selected,
    required this.expandable,
    required this.expanded,
    required this.onTap,
    required this.onToggleExpanded,
  });

  final String label;
  final int? count;
  final int depth;
  final bool selected;
  final bool expandable;
  final bool expanded;
  final VoidCallback onTap;
  final VoidCallback onToggleExpanded;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? scheme.primaryContainer.withValues(alpha: .55)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(4),
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.only(left: depth * 12.0, top: 1, bottom: 1),
          child: Row(
            children: [
              SizedBox(
                width: 20,
                child: expandable
                    ? InkWell(
                        onTap: onToggleExpanded,
                        child: Icon(
                          expanded
                              ? Icons.keyboard_arrow_down
                              : Icons.keyboard_arrow_right,
                          size: 16,
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
              Expanded(
                child: Tooltip(
                  message: label,
                  waitDuration: const Duration(milliseconds: 700),
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: selected
                          ? FontWeight.w600
                          : FontWeight.normal,
                    ),
                  ),
                ),
              ),
              if (count != null)
                Padding(
                  padding: const EdgeInsets.only(left: 4, right: 2),
                  child: Text(
                    '$count',
                    style: const TextStyle(fontSize: 11, color: Colors.black45),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class FilterPanel extends StatelessWidget {
  const FilterPanel({
    required this.width,
    required this.counts,
    required this.unclassifiedFbxCount,
    required this.typeFilter,
    required this.rigFilter,
    required this.characterRig,
    required this.modelTextureFilter,
    required this.hideIgnored,
    required this.hideZipAssets,
    required this.collapseVersions,
    required this.onCollapseVersionsChanged,
    required this.sourceRoots,
    required this.folderRoots,
    required this.selectedFolder,
    required this.expandedFolders,
    required this.onFolderSelected,
    required this.onFolderExpandToggled,
    required this.onTypeChanged,
    required this.onRigFilterChanged,
    required this.onModelTextureFilterChanged,
    required this.onHideIgnoredChanged,
    required this.onHideZipAssetsChanged,
    required this.onRemoveSource,
    required this.folderFilter,
    required this.folderFilterController,
    required this.onFolderFilterChanged,
    required this.catalogRulesStale,
    required this.onRescanAll,
    required this.onForceRescanAll,
    super.key,
  });

  final double width;
  final Map<String, int> counts;
  final int unclassifiedFbxCount;
  final String typeFilter;
  final String rigFilter;

  /// The chosen animation character's rig, so the compatible option can name
  /// it rather than being an unexplained toggle.
  final String? characterRig;
  final String modelTextureFilter;
  final bool hideIgnored;
  final bool hideZipAssets;
  final bool collapseVersions;
  final ValueChanged<bool> onCollapseVersionsChanged;
  final List<String> sourceRoots;
  final List<FolderNode> folderRoots;
  final String? selectedFolder;
  final Set<String> expandedFolders;
  final ValueChanged<String?> onFolderSelected;
  final ValueChanged<String> onFolderExpandToggled;
  final ValueChanged<String> onTypeChanged;
  final ValueChanged<String> onRigFilterChanged;
  final ValueChanged<String> onModelTextureFilterChanged;
  final String folderFilter;
  final TextEditingController folderFilterController;
  final ValueChanged<String> onFolderFilterChanged;
  final bool catalogRulesStale;
  final VoidCallback onRescanAll;
  final VoidCallback onForceRescanAll;
  final ValueChanged<bool> onHideIgnoredChanged;
  final ValueChanged<bool> onHideZipAssetsChanged;
  final ValueChanged<String> onRemoveSource;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: Material(
        color: const Color(0xfff7f8fb),
        child: ListView(
          padding: const EdgeInsets.all(14),
          children: [
            if (catalogRulesStale)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xfffff4e0),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xffe0c080)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'This catalog was scanned under older rules, so it '
                        'is missing file types added since -- Unreal assets, '
                        'most recently. The counts below understate what the '
                        'folders hold until they are rescanned.',
                        style: TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 6),
                      FilledButton.tonal(
                        onPressed: onRescanAll,
                        child: const Text('Rescan all folders'),
                      ),
                      const SizedBox(height: 4),
                      // Separate, and named for what it costs. The ordinary
                      // rescan keeps every probe result whose file has not
                      // changed; this one throws them away, which for this
                      // library is hours of importer runs. Worth having --
                      // the probe itself improves sometimes, and no
                      // comparison of timestamps can detect that -- but not
                      // worth reaching for by accident.
                      TextButton(
                        onPressed: onForceRescanAll,
                        child: const Text(
                          'Force full rescan (re-probes everything)',
                          style: TextStyle(fontSize: 11),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            const Text('Types', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            for (final type in [
              'all',
              'image',
              'texture',
              'model',
              'character',
              'animation',
              'audio',
              'unreal',
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Tooltip(
                  message:
                      (type == 'animation' || type == 'character') &&
                          unclassifiedFbxCount > 0
                      ? '$unclassifiedFbxCount FBX files have not been read '
                            'yet. Pick this filter to classify them.'
                      : type == 'character'
                      ? 'Models with a skeleton, read from the bones rather '
                            'than the file name.'
                      : type == 'unreal'
                      ? 'Unreal asset files. Listed so a pack that ships '
                            'nothing else is not mistaken for an empty '
                            'folder; they cannot be previewed.'
                      : '',
                  child: ChoiceChip(
                    selected: typeFilter == type,
                    // "(0)" would claim there are no animation clips when in
                    // fact nothing has looked yet.
                    label: Text(
                      (type == 'animation' || type == 'character') &&
                              unclassifiedFbxCount > 0
                          ? '${type.toUpperCase()} (${counts[type] ?? 0}+)'
                          : '${type.toUpperCase()} (${counts[type] ?? 0})',
                    ),
                    onSelected: (_) => onTypeChanged(type),
                  ),
                ),
              ),
            const SizedBox(height: 10),
            const Text(
              'Skeleton',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            const Text(
              'Read from the bones, not the file name.',
              style: TextStyle(fontSize: 11, color: Colors.black54),
            ),
            const SizedBox(height: 8),
            for (final option in [
              'all',
              if (characterRig != null) 'compatible',
              ...RigFamily.values.map((family) => family.name),
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: ChoiceChip(
                  selected: rigFilter == option,
                  label: Text(switch (option) {
                    'all' => 'Any skeleton',
                    'compatible' =>
                      'Works with my character '
                          '(${rigFamilyByName(characterRig).label})',
                    _ => rigFamilyByName(option).label,
                  }),
                  onSelected: (_) => onRigFilterChanged(option),
                ),
              ),
            if (characterRig != null)
              Padding(
                padding: const EdgeInsets.only(top: 2, bottom: 6),
                child: ChoiceChip(
                  selected:
                      typeFilter == 'animation' && rigFilter == 'compatible',
                  label: const Text('Only animations for my character'),
                  onSelected: (_) {
                    onTypeChanged('animation');
                    onRigFilterChanged('compatible');
                  },
                ),
              ),
            const SizedBox(height: 10),
            const Text(
              'Model textures',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            for (final filter in ['all', 'valid', 'missing'])
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: ChoiceChip(
                  selected: modelTextureFilter == filter,
                  label: Text(
                    filter == 'all'
                        ? 'All models'
                        : filter == 'valid'
                        ? 'With valid textures'
                        : 'Without valid textures',
                  ),
                  onSelected: (_) => onModelTextureFilterChanged(filter),
                ),
              ),
            const Divider(height: 28),
            CheckboxListTile(
              dense: true,
              value: hideIgnored,
              contentPadding: EdgeInsets.zero,
              title: const Text('Hide ignored'),
              onChanged: (value) => onHideIgnoredChanged(value ?? true),
            ),
            CheckboxListTile(
              dense: true,
              value: hideZipAssets,
              contentPadding: EdgeInsets.zero,
              title: const Text('Hide ZIP contents'),
              subtitle: const Text('Exclude assets indexed inside archives'),
              onChanged: (value) => onHideZipAssetsChanged(value ?? true),
            ),
            CheckboxListTile(
              dense: true,
              value: collapseVersions,
              contentPadding: EdgeInsets.zero,
              title: const Text('Collapse versions'),
              subtitle: const Text(
                'One row per model, not one per engine build',
              ),
              onChanged: (value) => onCollapseVersionsChanged(value ?? true),
            ),
            const Divider(height: 28),
            const Text(
              'Folders',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            TextField(
              controller: folderFilterController,
              onChanged: onFolderFilterChanged,
              decoration: InputDecoration(
                isDense: true,
                prefixIcon: const Icon(Icons.filter_alt_outlined, size: 18),
                hintText: 'Filter folders',
                suffixIcon: folderFilter.isEmpty
                    ? null
                    : IconButton(
                        icon: const Icon(Icons.close, size: 16),
                        onPressed: () {
                          folderFilterController.clear();
                          onFolderFilterChanged('');
                        },
                      ),
                border: const OutlineInputBorder(),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 8,
                ),
              ),
            ),
            const SizedBox(height: 6),
            FolderTreeView(
              roots: folderRoots,
              selectedFolder: selectedFolder,
              expandedFolders: expandedFolders,
              onSelect: onFolderSelected,
              onToggleExpanded: onFolderExpandToggled,
              filter: folderFilter,
            ),
            const Divider(height: 28),
            const Text(
              'Source Folders',
              style: TextStyle(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            if (sourceRoots.isEmpty)
              const Text(
                'No folders scanned yet.',
                style: TextStyle(color: Colors.black54),
              ),
            for (final root in sourceRoots)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: CopyablePathText(path: root)),
                    IconButton(
                      tooltip: 'Remove source',
                      icon: const Icon(Icons.close, size: 18),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 32,
                        minHeight: 32,
                      ),
                      padding: EdgeInsets.zero,
                      onPressed: () => onRemoveSource(root),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ViewModeButton extends StatelessWidget {
  const _ViewModeButton({
    required this.icon,
    required this.tooltip,
    required this.selected,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
      style: IconButton.styleFrom(
        backgroundColor: selected ? scheme.primaryContainer : null,
        foregroundColor: selected ? scheme.onPrimaryContainer : Colors.black54,
      ),
      icon: Icon(icon, size: 20),
    );
  }
}

class SearchAndSummary extends StatelessWidget {
  const SearchAndSummary({
    required this.controller,
    required this.visibleCount,
    required this.totalCount,
    required this.selectedCount,
    required this.sortMode,
    required this.gridMode,
    required this.onChanged,
    required this.onSortChanged,
    required this.onGridModeChanged,
    required this.onSelectAllVisible,
    required this.onClearSelection,
    super.key,
  });

  final TextEditingController controller;
  final int visibleCount;
  final int totalCount;
  final int selectedCount;
  final AssetSortMode sortMode;
  final bool gridMode;
  final ValueChanged<String> onChanged;
  final ValueChanged<AssetSortMode> onSortChanged;
  final ValueChanged<bool> onGridModeChanged;
  final VoidCallback onSelectAllVisible;
  final VoidCallback onClearSelection;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 8, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: controller,
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: 'Search, or scope it: tag=grungy name=door',
                    // Parsed here rather than plumbed down from the list,
                    // because a refusal is a property of the text in the box
                    // and nothing else. parseAssetQuery is a scan of a short
                    // string, and build already runs on every keystroke.
                    errorText: parseAssetQuery(controller.text).error,
                    helperText: controller.text.trim().isEmpty
                        ? 'name, path, tag, type, ext, rig -- `or` to widen'
                        : null,
                    border: const OutlineInputBorder(),
                    isDense: true,
                    suffixIcon: controller.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () {
                              controller.clear();
                              onChanged('');
                            },
                          ),
                  ),
                  onChanged: onChanged,
                ),
              ),
              const SizedBox(width: 6),
              // List and grid answer different questions: "which file is this"
              // versus "which one looks right".
              // Two IconButtons rather than ToggleButtons: a Tooltip placed
              // as a direct child of ToggleButtons corrupts the Windows
              // accessibility tree, and the app then hard-crashes inside
              // flutter_windows.dll on the next window resize. IconButton's
              // own tooltip is safe and is what the rest of the app uses.
              _ViewModeButton(
                icon: Icons.view_list,
                tooltip: 'List view',
                selected: !gridMode,
                onPressed: () => onGridModeChanged(false),
              ),
              _ViewModeButton(
                icon: Icons.grid_view,
                tooltip: 'Thumbnail grid',
                selected: gridMode,
                onPressed: () => onGridModeChanged(true),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Text(
                '$visibleCount / $totalCount',
                style: const TextStyle(color: Colors.black54),
              ),
              const SizedBox(width: 10),
              DropdownButtonHideUnderline(
                child: DropdownButton<AssetSortMode>(
                  value: sortMode,
                  isDense: true,
                  focusColor: Colors.transparent,
                  items: [
                    for (final mode in AssetSortMode.values)
                      DropdownMenuItem(
                        value: mode,
                        child: Text(
                          'Sort: ${mode.label}',
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                  ],
                  onChanged: (next) {
                    if (next != null) onSortChanged(next);
                  },
                ),
              ),
              const Spacer(),
              if (visibleCount > 0)
                TextButton(
                  onPressed: onSelectAllVisible,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  child: const Text('Select all'),
                ),
              if (selectedCount > 0)
                TextButton(
                  onPressed: onClearSelection,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                  ),
                  child: Text('Clear ($selectedCount)'),
                ),
            ],
          ),
          // An empty list after a filter change used to be explained by
          // clearing the search. The search now survives, so the list explains
          // itself instead -- otherwise the view looks broken rather than
          // filtered.
          if (visibleCount == 0 && controller.text.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Still searching for "${controller.text.trim()}". '
                      'Nothing in this view matches.',
                      style: const TextStyle(color: Colors.black54),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      controller.clear();
                      onChanged('');
                    },
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    child: const Text('Clear search'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Icon shown for an asset's kind, used by both the list and the grid.
IconData iconForAssetType(String effectiveType) => switch (effectiveType) {
  'image' => Icons.image_outlined,
  'texture' => Icons.texture,
  'audio' => Icons.graphic_eq,
  'animation' => Icons.directions_run,
  'model' => Icons.view_in_ar_outlined,
  'unreal' => Icons.videogame_asset_outlined,
  _ => Icons.insert_drive_file_outlined,
};

typedef AssetSelectCallback =
    void Function(AssetItem asset, bool selected, {bool range});

/// What a collapsed row stands for: `x7`, with the files behind it listed
/// on hover.
///
/// The count is of rows the list would have shown without collapsing, not
/// of every copy in the catalog, so that turning the toggle off accounts
/// for exactly what the badge claimed.
class VersionCountBadge extends StatelessWidget {
  const VersionCountBadge({required this.members, super.key});

  final List<AssetItem> members;

  @override
  Widget build(BuildContext context) {
    final byExt = <String, int>{};
    for (final member in members) {
      final ext = member.ext.toUpperCase();
      byExt[ext] = (byExt[ext] ?? 0) + 1;
    }
    final summary = [
      for (final entry in byExt.entries)
        entry.value > 1 ? '${entry.value} x ${entry.key}' : entry.key,
    ].join(', ');

    return Tooltip(
      message: '${members.length} files of this model: $summary'
          '\n\n${members.map((member) => member.path).join('\n')}',
      waitDuration: const Duration(milliseconds: 400),
      child: Container(
        margin: const EdgeInsets.only(right: 6),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.secondaryContainer,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Text(
          'x${members.length}',
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}

class AssetList extends StatelessWidget {
  const AssetList({
    required this.assets,
    required this.versionMembers,
    required this.active,
    required this.selectedIds,
    required this.onActivate,
    required this.onSelect,
    required this.onIgnoredChanged,
    super.key,
  });

  final List<AssetItem> assets;

  /// The files each row stands for, by row id, where a row stands for more
  /// than one. Empty while collapsing is off.
  final Map<String, List<AssetItem>> versionMembers;

  final AssetItem? active;
  final Set<String> selectedIds;
  final ValueChanged<AssetItem> onActivate;
  final AssetSelectCallback onSelect;
  final void Function(AssetItem asset, bool ignored) onIgnoredChanged;

  @override
  Widget build(BuildContext context) {
    if (assets.isEmpty) {
      return const Center(child: Text('Scan a folder to catalog assets.'));
    }

    return ListView.builder(
      itemCount: assets.length,
      itemBuilder: (context, index) {
        final asset = assets[index];
        final isActive = active?.id == asset.id;
        final isSelected = selectedIds.contains(asset.id);
        return Material(
          color: isActive
              ? Theme.of(
                  context,
                ).colorScheme.primaryContainer.withValues(alpha: .55)
              : Colors.transparent,
          child: InkWell(
            onTap: () => onActivate(asset),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Row(
                children: [
                  Tooltip(
                    message: isSelected
                        ? 'Selected for copy'
                        : 'Select for copy (shift-click for a range)',
                    child: Checkbox(
                      value: isSelected,
                      visualDensity: VisualDensity.compact,
                      onChanged: (value) => onSelect(
                        asset,
                        value ?? false,
                        range: HardwareKeyboard.instance.isShiftPressed,
                      ),
                    ),
                  ),
                  Icon(
                    iconForAssetType(asset.effectiveType),
                    size: 18,
                    color: Colors.black54,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          asset.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: isActive
                                ? FontWeight.w600
                                : FontWeight.normal,
                            decoration: asset.ignored
                                ? TextDecoration.lineThrough
                                : null,
                            color: asset.ignored ? Colors.black45 : null,
                          ),
                        ),
                        Tooltip(
                          message: asset.path,
                          waitDuration: const Duration(milliseconds: 600),
                          child: Text(
                            asset.relativePath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 11,
                              color: Colors.black54,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (versionMembers[asset.id] case final members?)
                    VersionCountBadge(members: members),
                  Text(
                    asset.ext.toUpperCase(),
                    style: const TextStyle(fontSize: 11, color: Colors.black45),
                  ),
                  // An eye reads as "hidden", where a second unlabelled
                  // checkbox next to the select box did not.
                  IconButton(
                    tooltip: asset.ignored
                        ? 'Ignored - click to un-ignore'
                        : 'Ignore this asset',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    icon: Icon(
                      asset.ignored
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                      size: 17,
                      color: asset.ignored ? Colors.black87 : Colors.black26,
                    ),
                    onPressed: () => onIgnoredChanged(asset, !asset.ignored),
                  ),
                  IconButton(
                    tooltip: 'Show in Explorer',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    icon: const Icon(Icons.folder_open_outlined, size: 15),
                    onPressed: () => revealAssetInExplorer(asset),
                  ),
                  IconButton(
                    tooltip: 'Copy asset path',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    icon: const Icon(Icons.content_copy, size: 15),
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: asset.path));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Asset path copied.')),
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Thumbnail grid. Recognising an asset by eye is most of what this app is
/// for, and a column of filenames does not support that.
class AssetGrid extends StatelessWidget {
  const AssetGrid({
    required this.assets,
    required this.versionMembers,
    required this.active,
    required this.selectedIds,
    required this.onActivate,
    required this.onSelect,
    super.key,
  });

  final List<AssetItem> assets;

  /// The files each tile stands for, by row id. See [AssetList].
  final Map<String, List<AssetItem>> versionMembers;

  final AssetItem? active;
  final Set<String> selectedIds;
  final ValueChanged<AssetItem> onActivate;
  final AssetSelectCallback onSelect;

  @override
  Widget build(BuildContext context) {
    if (assets.isEmpty) {
      return const Center(child: Text('Scan a folder to catalog assets.'));
    }

    return GridView.builder(
      padding: const EdgeInsets.all(8),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 140,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 0.82,
      ),
      itemCount: assets.length,
      itemBuilder: (context, index) {
        final asset = assets[index];
        final isSelected = selectedIds.contains(asset.id);
        return AssetGridTile(
          versionMembers: versionMembers[asset.id],
          asset: asset,
          allAssets: assets,
          isActive: active?.id == asset.id,
          isSelected: isSelected,
          onActivate: () => onActivate(asset),
          onToggleSelected: () => onSelect(
            asset,
            !isSelected,
            range: HardwareKeyboard.instance.isShiftPressed,
          ),
        );
      },
    );
  }
}

class AssetGridTile extends StatelessWidget {
  const AssetGridTile({
    required this.asset,
    required this.versionMembers,
    required this.allAssets,
    required this.isActive,
    required this.isSelected,
    required this.onActivate,
    required this.onToggleSelected,
    super.key,
  });

  final AssetItem asset;
  final List<AssetItem> allAssets;

  /// The files this tile stands for, or null when it is the only copy.
  final List<AssetItem>? versionMembers;

  final bool isActive;
  final bool isSelected;
  final VoidCallback onActivate;
  final VoidCallback onToggleSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: asset.relativePath,
      waitDuration: const Duration(milliseconds: 600),
      child: Material(
        color: isActive
            ? scheme.primaryContainer.withValues(alpha: .5)
            : const Color(0xfff4f6fa),
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: onActivate,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: isActive ? scheme.primary : Colors.black12,
                width: isActive ? 2 : 1,
              ),
            ),
            child: Column(
              children: [
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: AssetThumbnail(
                            asset: asset,
                            allAssets: allAssets,
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        child: Checkbox(
                          value: isSelected,
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                          onChanged: (_) => onToggleSelected(),
                        ),
                      ),
                      if (asset.ignored)
                        const Positioned(
                          top: 4,
                          right: 4,
                          child: Icon(
                            Icons.visibility_off_outlined,
                            size: 16,
                            color: Colors.black45,
                          ),
                        ),
                      if (versionMembers case final members?)
                        Positioned(
                          bottom: 2,
                          right: 2,
                          child: VersionCountBadge(members: members),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
                  child: Text(
                    asset.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      decoration: asset.ignored
                          ? TextDecoration.lineThrough
                          : null,
                      color: asset.ignored ? Colors.black45 : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Renders small previews of models for the grid, and remembers them.
///
/// A grid of file-type icons does not answer "which one is the crate", which
/// is the whole reason to look at a grid. Rendering costs an FBX import, so
/// this is strictly on demand: only tiles that are actually built ask for one,
/// a couple render at a time, and results are kept in a bounded cache.
class ModelThumbnailCache {
  ModelThumbnailCache._();

  static const size = 128;
  static const maxEntries = 300;
  static const _maxConcurrent = 2;

  /// Requests waiting to render. Beyond this the oldest are dropped: they are
  /// almost certainly off screen by now, and asking again is cheap.
  static const maxQueued = 48;

  /// Rendering a thumbnail means importing the model. Turn this off to keep
  /// the grid to plain type icons -- tests do, so that unrelated widget tests
  /// are not dragged into FBX imports.
  static bool enabled = true;

  static final _entries = <String, ui.Image?>{};
  static final _pending = <String>{};
  static final _queue = Queue<_ThumbnailRequest>();
  static var _running = 0;

  /// Bumped whenever a thumbnail lands, so grids can rebuild.
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Rendered thumbnails started. Test visibility only.
  static int renderCount = 0;

  /// Returns the cached image, or null and schedules a render.
  static ui.Image? imageFor(AssetItem asset, List<AssetItem> allAssets) {
    if (!enabled) return null;
    final cached = _entries.remove(asset.id);
    if (cached != null) {
      _entries[asset.id] = cached;
      return cached;
    }
    if (_entries.containsKey(asset.id)) {
      // Known to be unrenderable; do not keep trying.
      return null;
    }
    if (_pending.add(asset.id)) {
      // Newest first: while scrolling, the tile you are looking at now matters
      // more than one you flew past. An unbounded queue would keep rendering
      // thousands of thumbnails nobody can see any more.
      _queue.addFirst(_ThumbnailRequest(asset, allAssets));
      while (_queue.length > maxQueued) {
        _pending.remove(_queue.removeLast().asset.id);
      }
      unawaited(_drain());
    }
    return null;
  }

  static Future<void> _drain() async {
    if (_running >= _maxConcurrent || _queue.isEmpty) return;
    _running += 1;
    while (_queue.isNotEmpty) {
      final request = _queue.removeFirst();
      ui.Image? image;
      try {
        renderCount += 1;
        image = await renderModelThumbnail(
          request.asset,
          allAssets: request.allAssets,
        );
      } catch (_) {
        image = null;
      }
      _entries[request.asset.id] = image;
      _pending.remove(request.asset.id);
      while (_entries.length > maxEntries) {
        final oldest = _entries.keys.first;
        _entries.remove(oldest)?.dispose();
      }
      revision.value += 1;
    }
    _running -= 1;
  }

  /// Test visibility: how many requests are waiting.
  static int get queuedCount => _queue.length;

  static void clear() {
    for (final image in _entries.values) {
      image?.dispose();
    }
    _entries.clear();
    _pending.clear();
    _queue.clear();
    revision.value += 1;
  }
}

class _ThumbnailRequest {
  const _ThumbnailRequest(this.asset, this.allAssets);
  final AssetItem asset;
  final List<AssetItem> allAssets;
}

/// Draws one model into a square image with the same painter the preview uses,
/// so a thumbnail looks like what you get when you click it.
Future<ui.Image?> renderModelThumbnail(
  AssetItem asset, {
  List<AssetItem> allAssets = const [],
  int size = ModelThumbnailCache.size,
}) async {
  countUiStage('thumbnail');
  final mesh = await MeshLoadCache.load(asset, allAssets: allAssets);
  if (mesh.isAnimationOnly || mesh.faces.isEmpty) return null;

  // Same rasteriser as the preview, so a thumbnail matches what you get when
  // you click it -- including depth-correct overlaps.
  final raster = rasterizeMesh(
    mesh: mesh,
    yaw: -0.6,
    pitch: 0.35,
    zoom: 1,
    width: size,
    height: size,
    renderMode: RenderMode.textured,
    lightingMode: LightingMode.corner,
    cullBackFaces: true,
    backgroundArgb: 0x00000000,
  );
  return imageFromRaster(raster);
}

/// Image thumbnails are decoded at tile size, not full size: a 4K texture
/// atlas decoded per tile would exhaust memory in a grid of any size.
class AssetThumbnail extends StatelessWidget {
  const AssetThumbnail({
    required this.asset,
    this.allAssets = const [],
    super.key,
  });

  final AssetItem asset;
  final List<AssetItem> allAssets;

  static const _decodeWidth = 160;

  @override
  Widget build(BuildContext context) {
    if (asset.type == 'model' && asset.modelKind != 'animation') {
      return ModelThumbnail(asset: asset, allAssets: allAssets);
    }
    if (asset.type == 'image') {
      if (isZipVirtualPath(asset.path)) {
        return FutureBuilder<Uint8List?>(
          future: ZipThumbnailCache.bytesFor(asset),
          builder: (context, snapshot) {
            final bytes = snapshot.data;
            if (bytes == null || bytes.isEmpty) return _fallbackIcon();
            return Image.memory(
              bytes,
              fit: BoxFit.contain,
              cacheWidth: _decodeWidth,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => _fallbackIcon(),
            );
          },
        );
      }
      return Image.file(
        File(asset.path),
        fit: BoxFit.contain,
        cacheWidth: _decodeWidth,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => _fallbackIcon(),
      );
    }
    return _fallbackIcon();
  }

  Widget _fallbackIcon() {
    return Center(
      child: Icon(
        iconForAssetType(asset.effectiveType),
        size: 34,
        color: Colors.black26,
      ),
    );
  }
}

/// Shows a model's rendered thumbnail once it exists, and its type icon until
/// then, so the grid fills in as you look at it instead of blocking.
class ModelThumbnail extends StatelessWidget {
  const ModelThumbnail({
    required this.asset,
    required this.allAssets,
    super.key,
  });

  final AssetItem asset;
  final List<AssetItem> allAssets;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: ModelThumbnailCache.revision,
      builder: (context, _, _) {
        final image = ModelThumbnailCache.imageFor(asset, allAssets);
        if (image == null) {
          return Center(
            child: Icon(
              iconForAssetType(asset.effectiveType),
              size: 34,
              color: Colors.black26,
            ),
          );
        }
        return RawImage(image: image, fit: BoxFit.contain);
      },
    );
  }
}

/// Small bounded cache of decompressed ZIP entries for thumbnails. Without it
/// scrolling a grid re-inflates the same archive entries continuously.
class ZipThumbnailCache {
  ZipThumbnailCache._();

  static const maxEntries = 200;
  static final _entries = <String, Future<Uint8List?>>{};

  static Future<Uint8List?> bytesFor(AssetItem asset) {
    final cached = _entries.remove(asset.id);
    if (cached != null) {
      _entries[asset.id] = cached;
      return cached;
    }
    final future = readZipVirtualAssetBytesByPath(asset.path);
    _entries[asset.id] = future;
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    return future;
  }

  static void clear() => _entries.clear();
}

/// What the preview panel shows for an asset.
///
/// A value rather than a chain of `if`s inside the widget, because the bug this
/// replaces was in the dispatch itself: every type that was not `image` or
/// `model` fell through to the audio player, which handed Unreal bytes to a
/// plugin that crashes the process on malformed input. A plain function can be
/// asserted over every type without pumping a widget or loading a plugin.
enum PreviewKind {
  image,
  model,

  /// A model inside an archive in a format the in-memory reader cannot open.
  zipModelUnsupported,
  audio,

  /// Unreal's own cooked assets. Indexed, never previewable.
  unreal,

  /// Catalogued, but nothing here can draw it.
  none,
}

PreviewKind previewKindFor(AssetItem item) {
  if (item.type == 'image') return PreviewKind.image;
  if (item.type == 'model') {
    if (!previewableModelExts.contains(item.ext)) {
      return PreviewKind.zipModelUnsupported;
    }
    if (isZipVirtualPath(item.path) &&
        !inArchiveModelExts.contains(item.ext)) {
      return PreviewKind.zipModelUnsupported;
    }
    return PreviewKind.model;
  }
  if (item.type == 'audio') return PreviewKind.audio;
  if (item.type == 'unreal') return PreviewKind.unreal;
  return PreviewKind.none;
}

class PreviewPanel extends StatefulWidget {
  const PreviewPanel({
    required this.asset,
    required this.allAssets,
    required this.catalogRevision,
    required this.onActivateAsset,
    this.rigBones = const {},
    super.key,
  });

  final AssetItem? asset;
  final List<AssetItem> allAssets;
  final int catalogRevision;
  final ValueChanged<AssetItem> onActivateAsset;

  /// The bone names behind each rig signature, for the pairing lists.
  final Map<String, List<String>> rigBones;

  @override
  State<PreviewPanel> createState() => _PreviewPanelState();
}

class _PreviewPanelState extends State<PreviewPanel> {
  double detailsWidth = 360;

  /// The other half of a pairing being tried out: a clip when a model is
  /// selected, a model when a clip is selected.
  ///
  /// Deliberately not [AnimationCharacter]: that is the character Mike chose
  /// and it drives every clip preview in the app. Auditioning is "show me
  /// this pair now", and it must not quietly replace a choice he made.
  AssetItem? audition;

  void _setAudition(AssetItem? asset) => setState(() => audition = asset);

  @override
  void didUpdateWidget(covariant PreviewPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Selecting something else ends the audition: it was a pairing with the
    // old selection, and keeping it would play a clip against a model the
    // user is no longer looking at.
    if (oldWidget.asset?.path != widget.asset?.path && audition != null) {
      audition = null;
    }
  }

  // Same reason as the diagnostics panel: a future built inline in build()
  // re-read and re-inflated the archive entry on every rebuild.
  String? _zipBytesKey;
  Future<Uint8List?>? _zipBytesFuture;

  Future<Uint8List?> _zipBytesFor(AssetItem item) {
    final key = '${item.id}|${widget.catalogRevision}';
    if (_zipBytesKey != key || _zipBytesFuture == null) {
      _zipBytesKey = key;
      _zipBytesFuture = readZipVirtualAssetBytesByPath(item.path);
    }
    return _zipBytesFuture!;
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.asset;
    if (item == null) {
      return const Center(child: Text('Select an asset to preview.'));
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxDetails = math.max(260.0, constraints.maxWidth - 360);
        final clampedDetailsWidth = detailsWidth
            .clamp(260.0, maxDetails)
            .toDouble();
        if (clampedDetailsWidth != detailsWidth) {
          detailsWidth = clampedDetailsWidth;
        }

        return Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _previewFor(item)),
              const SizedBox(width: 8),
              VerticalResizeHandle(
                onDrag: (delta) {
                  setState(() {
                    detailsWidth = (detailsWidth - delta)
                        .clamp(260.0, maxDetails)
                        .toDouble();
                  });
                },
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: clampedDetailsWidth,
                child: AssetDetailsPanel(
                  item: item,
                  allAssets: widget.allAssets,
                  catalogRevision: widget.catalogRevision,
                  onActivateAsset: widget.onActivateAsset,
                  rigBones: widget.rigBones,
                  audition: audition,
                  onAudition: _setAudition,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// The pairing being auditioned, drawn in place of the still model.
  Widget _auditionPreview(AssetItem item, AssetItem other) {
    final model = item.effectiveType == 'animation' ? other : item;
    final clip = item.effectiveType == 'animation' ? item : other;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              const Icon(Icons.play_circle_outline, size: 18),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Auditioning ${clip.name} on ${model.name}',
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              TextButton.icon(
                onPressed: () => _setAudition(null),
                icon: const Icon(Icons.stop, size: 16),
                label: const Text('Stop'),
              ),
            ],
          ),
        ),
        Expanded(
          child: FutureBuilder<MeshModel>(
            // The clip is read the same way the still preview reads a model,
            // so an audition costs the same one import and hits the same
            // cache the next time.
            future: MeshLoadCache.load(clip, allAssets: widget.allAssets),
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              final loaded = snapshot.data;
              if (loaded == null || loaded.skeleton == null) {
                return Center(
                  child: Text('${clip.name} carries no motion to play.'),
                );
              }
              return AnimationClipPreview(
                mesh: loaded,
                allAssets: widget.allAssets,
                clipPath: clip.path,
                auditionCharacterPath: model.path,
              );
            },
          ),
        ),
      ],
    );
  }

  /// The twin's picture, with a line saying whose it is.
  ///
  /// The details panel goes on describing the selected file -- its path, its
  /// size, its type. Only the picture is borrowed, and the banner says so,
  /// because a .uasset that silently showed a model would be claiming Atlas
  /// can read Unreal's format.
  Widget _twinPreview(AssetItem item, AssetItem twin) {
    return Column(
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: const Color(0xfff2f5f9),
            border: Border.all(color: Colors.black12),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                const Icon(Icons.link, size: 16, color: Colors.black54),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    item.type == 'unreal'
                        ? 'Showing the ${twin.ext.toUpperCase()} twin: '
                              '${twin.name}. .${item.ext} files can only be '
                              'opened in Unreal Engine.'
                        : 'Showing the ${twin.ext.toUpperCase()} twin: '
                              '${twin.name}. Atlas cannot read .${item.ext} '
                              'yet.',
                    style: const TextStyle(fontSize: 12, color: Colors.black54),
                  ),
                ),
                TextButton(
                  onPressed: () => widget.onActivateAsset(twin),
                  child: const Text('Open it'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ModelPreview(
            asset: twin,
            allAssets: widget.allAssets,
            catalogRevision: widget.catalogRevision,
          ),
        ),
      ],
    );
  }

  Widget _previewFor(AssetItem item) {
    final other = audition;
    if (other != null) return _auditionPreview(item, other);
    final kind = previewKindFor(item);

    // A file Atlas cannot draw, with a file beside it that it can: 56% of
    // the .uasset files in this library have an FBX or OBJ twin, and every
    // DAE and glTF does.
    if (kind == PreviewKind.unreal ||
        kind == PreviewKind.none ||
        kind == PreviewKind.zipModelUnsupported) {
      final twin = previewableTwinOf(item, widget.allAssets);
      if (twin != null) return _twinPreview(item, twin);
    }

    if (kind == PreviewKind.image) {
      if (isZipVirtualPath(item.path)) {
        return FutureBuilder<Uint8List?>(
          future: _zipBytesFor(item),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            final bytes = snapshot.data;
            if (bytes == null || bytes.isEmpty) {
              return const Center(
                child: Text('Could not read image bytes from ZIP entry.'),
              );
            }
            return ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: ColoredBox(
                color: const Color(0xffe9edf3),
                child: Center(
                  child: InteractiveViewer(
                    child: Image.memory(
                      bytes,
                      fit: BoxFit.contain,
                      errorBuilder: (_, error, _) =>
                          Text('Image failed to load: $error'),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      }

      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: ColoredBox(
          color: const Color(0xffe9edf3),
          child: Center(
            child: InteractiveViewer(
              child: Image.file(
                File(item.path),
                fit: BoxFit.contain,
                errorBuilder: (_, error, _) =>
                    Text('Image failed to load: $error'),
              ),
            ),
          ),
        ),
      );
    }

    if (kind == PreviewKind.zipModelUnsupported) {
      return _unsupportedZipModelPreview(item);
    }

    if (kind == PreviewKind.model) {
      return ModelPreview(
        asset: item,
        allAssets: widget.allAssets,
        catalogRevision: widget.catalogRevision,
      );
    }

    if (kind == PreviewKind.audio) {
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border.all(color: Colors.black12),
          borderRadius: BorderRadius.circular(8),
          color: const Color(0xfff2f5f9),
        ),
        child: AudioPreview(asset: item),
      );
    }

    final String message;
    if (kind == PreviewKind.unreal) {
      message = 'Unreal asset. It can only be opened in Unreal Engine.';
    } else if (item.ext.isEmpty) {
      message = 'No preview for this file.';
    } else {
      message = 'No preview for .${item.ext.toUpperCase()} files.';
    }

    return PlainPreview(
      icon: iconForAssetType(item.type),
      name: item.name,
      message: message,
    );
  }

  Widget _unsupportedZipModelPreview(AssetItem item) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: Colors.black12),
        borderRadius: BorderRadius.circular(8),
        color: const Color(0xfff2f5f9),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            'Preview for ${item.ext.toUpperCase()} inside ZIP is not available yet.\n'
            'Images, audio, and OBJ entries preview in-memory.\n'
            'Use Copy to extract this asset if you need external-tool preview.',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.black54),
          ),
        ),
      ),
    );
  }
}

/// The panel for an asset nothing can draw: an icon, the file name, and why.
///
/// Styled from `_unsupportedZipModelPreview` so it reads as the same app.
class PlainPreview extends StatelessWidget {
  const PlainPreview({
    required this.icon,
    required this.name,
    required this.message,
    super.key,
  });

  final IconData icon;
  final String name;
  final String message;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: Colors.black12),
        borderRadius: BorderRadius.circular(8),
        color: const Color(0xfff2f5f9),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 48, color: Colors.black26),
              const SizedBox(height: 12),
              Text(
                name,
                textAlign: TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.black54),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Whether [bytes] actually start like the audio container their extension
/// claims.
///
/// audioplayers_windows dies with an access violation on malformed input --
/// a native crash Dart cannot catch -- so nothing unverified may reach it.
/// Confirmed against a 268-byte AppleDouble stub named ".mp3", which took the
/// whole app down.
bool looksLikePlayableAudio(List<int> bytes, String ext) {
  if (bytes.length < 12) return false;

  bool startsWith(List<int> magic, {int offset = 0}) {
    if (bytes.length < offset + magic.length) return false;
    for (var i = 0; i < magic.length; i += 1) {
      if (bytes[offset + i] != magic[i]) return false;
    }
    return true;
  }

  switch (ext) {
    case 'mp3':
      // ID3v2 tag, or an MPEG frame sync (11 set bits).
      if (startsWith([0x49, 0x44, 0x33])) return true;
      return bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0;
    case 'wav':
      return startsWith([0x52, 0x49, 0x46, 0x46]) &&
          startsWith([0x57, 0x41, 0x56, 0x45], offset: 8);
    case 'ogg':
      return startsWith([0x4F, 0x67, 0x67, 0x53]);
    case 'flac':
      return startsWith([0x66, 0x4C, 0x61, 0x43]) ||
          startsWith([0x49, 0x44, 0x33]);
    case 'mid':
    case 'midi':
      return startsWith([0x4D, 0x54, 0x68, 0x64]);
  }
  // An extension this function does not know is not audio. It used to answer
  // true here, which is only safe if nothing but audio can reach the player --
  // and the preview panel's fall-through meant .uasset could.
  return false;
}

class AudioPreview extends StatefulWidget {
  const AudioPreview({required this.asset, super.key});

  final AssetItem asset;

  @override
  State<AudioPreview> createState() => _AudioPreviewState();
}

class _AudioPreviewState extends State<AudioPreview> {
  final player = AudioPlayer();
  StreamSubscription<Duration>? positionSub;
  StreamSubscription<Duration>? durationSub;
  StreamSubscription<PlayerState>? stateSub;

  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  PlayerState state = PlayerState.stopped;
  String? unplayableReason;

  @override
  void initState() {
    super.initState();
    durationSub = player.onDurationChanged.listen((next) {
      if (!mounted) return;
      setState(() => duration = next);
    });
    positionSub = player.onPositionChanged.listen((next) {
      if (!mounted) return;
      setState(() => position = next);
    });
    stateSub = player.onPlayerStateChanged.listen((next) {
      if (!mounted) return;
      setState(() => state = next);
    });
  }

  @override
  void didUpdateWidget(covariant AudioPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.path != widget.asset.path) {
      unawaited(player.stop());
      setState(() {
        position = Duration.zero;
        duration = Duration.zero;
        state = PlayerState.stopped;
        unplayableReason = null;
      });
    }
  }

  @override
  void dispose() {
    unawaited(positionSub?.cancel());
    unawaited(durationSub?.cancel());
    unawaited(stateSub?.cancel());
    unawaited(player.dispose());
    super.dispose();
  }

  Future<void> playPause() async {
    if (state == PlayerState.playing) {
      await player.pause();
      return;
    }

    try {
      if (isZipVirtualPath(widget.asset.path)) {
        final bytes = await readZipVirtualAssetBytesByPath(widget.asset.path);
        if (bytes == null || bytes.isEmpty) {
          _reportUnplayable('This archive entry could not be read.');
          return;
        }
        if (!looksLikePlayableAudio(bytes, widget.asset.ext)) {
          _reportUnplayable(
            'This file does not contain ${widget.asset.ext.toUpperCase()} '
            'audio data, so it cannot be played.',
          );
          return;
        }
        await player.play(BytesSource(bytes));
        return;
      }

      final file = File(widget.asset.path);
      if (!file.existsSync()) {
        _reportUnplayable('The file is no longer at this path.');
        return;
      }
      final header = await file.openRead(0, 32).expand((c) => c).toList();
      if (!looksLikePlayableAudio(header, widget.asset.ext)) {
        _reportUnplayable(
          'This file does not contain ${widget.asset.ext.toUpperCase()} '
          'audio data, so it cannot be played.',
        );
        return;
      }
      await player.play(DeviceFileSource(widget.asset.path));
    } catch (error) {
      _reportUnplayable('Playback failed: $error');
    }
  }

  void _reportUnplayable(String message) {
    if (!mounted) return;
    setState(() => unplayableReason = message);
  }

  String asClock(Duration value) {
    final minutes = value.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = value.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final maxMillis = duration.inMilliseconds <= 0
        ? 1.0
        : duration.inMilliseconds.toDouble();
    final posMillis = position.inMilliseconds
        .clamp(0, duration.inMilliseconds)
        .toDouble();

    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.graphic_eq, size: 56, color: Colors.black54),
          const SizedBox(height: 16),
          Text(widget.asset.name, style: const TextStyle(fontSize: 16)),
          const SizedBox(height: 14),
          Slider(
            value: posMillis,
            min: 0,
            max: maxMillis,
            onChanged: duration.inMilliseconds <= 0
                ? null
                : (value) {
                    player.seek(Duration(milliseconds: value.round()));
                  },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              children: [
                Text(asClock(position)),
                const Spacer(),
                Text(asClock(duration)),
              ],
            ),
          ),
          const SizedBox(height: 12),
          if (unplayableReason != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                unplayableReason!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xffb3261e)),
              ),
            ),
          FilledButton.icon(
            onPressed: playPause,
            icon: Icon(
              state == PlayerState.playing ? Icons.pause : Icons.play_arrow,
            ),
            label: Text(
              state == PlayerState.playing ? 'Pause preview' : 'Play preview',
            ),
          ),
        ],
      ),
    );
  }
}

class ModelPreview extends StatefulWidget {
  const ModelPreview({
    required this.asset,
    required this.allAssets,
    required this.catalogRevision,
    super.key,
  });

  final AssetItem asset;
  final List<AssetItem> allAssets;
  final int catalogRevision;

  @override
  State<ModelPreview> createState() => _ModelPreviewState();
}

class _ModelPreviewState extends State<ModelPreview> {
  late Future<MeshModel> meshFuture;
  final ViewportCamera camera = ViewportCamera();
  double get yaw => camera.yaw;
  double get pitch => camera.pitch;
  double get zoom => camera.zoom;
  double get panX => camera.panX;
  double get panY => camera.panY;
  RenderMode renderMode = RenderMode.textured;
  int checkerSquareSize = 16;
  String? uvSetOverride;
  LightingMode lightingMode = LightingMode.corner;
  bool cullBackFaces = true;

  /// A texture the user picked by hand, overriding whatever resolved.
  String? chosenTexturePath;
  bool showVariantGrid = false;
  bool showAttachments = false;
  bool showSlots = false;

  /// Whether a modular kit is drawn one variant per slot, or whole.
  ///
  /// True by default, because a kit drawn whole is eight heads in the same
  /// place. Turning it off is how you see what the file actually holds.
  bool slotsApplied = true;

  /// Which variant each slot is showing, by [ObjectSlot.key] so the choice
  /// survives a reload -- picking a different texture rebuilds the mesh, and
  /// losing the assembly to that would be its own bug.
  final Map<String, int> slotChoice = <String, int>{};

  /// The mesh most recently drawn, kept so a re-dress does not blank the view.
  MeshModel? _shownMesh;

  /// Attachment asset paths currently worn, in the order they were put on.
  final Set<String> wornPaths = <String>{};

  /// Set when the grid mode is chosen by hand; null means read it off the
  /// model, which is right far more often than not.
  VariantGridMode? variantModeChoice;

  /// Memoised, because finding variants walks the whole catalog and counting
  /// coverage walks every face. Both depend only on the loaded mesh, and doing
  /// either per frame while the camera drags would cost more than the feature
  /// is worth.
  MeshModel? _variantsFor;
  List<AssetItem> _variants = const [];
  bool _stackedByMaterial = false;
  bool _stackedByObject = false;
  List<ObjectSlot> _slots = const [];
  Int32List _objectFaceCounts = Int32List(0);

  /// Depends on the catalog rather than the mesh, but is measured with it so
  /// the whole walk happens once per model rather than once per frame.
  List<AssetItem> _attachments = const [];

  void _measureVariants(MeshModel mesh) {
    if (identical(_variantsFor, mesh)) return;
    _variantsFor = mesh;
    _variants = findTextureVariants(
      mesh: mesh,
      model: widget.asset,
      allAssets: widget.allAssets,
    );
    _stackedByMaterial = materialsAreStackedVariants(mesh);
    _stackedByObject = objectsAreStackedVariants(mesh);
    // A character sheet is taken apart by [visibleObject] instead; see
    // [modelIsModularKit].
    _slots = _stackedByObject ? const [] : objectSlotsOf(mesh);
    _objectFaceCounts = objectFaceCounts(mesh);
    _attachments = mesh.skeleton == null
        ? const []
        : findAttachmentCandidates(
            character: widget.asset,
            allAssets: widget.allAssets,
          );
  }

  List<AssetItem> attachmentsFor(MeshModel mesh) {
    _measureVariants(mesh);
    return _attachments;
  }

  List<AssetItem> textureVariantsOf(MeshModel mesh) {
    _measureVariants(mesh);
    return _variants;
  }

  /// The kit's interchangeable slots, or nothing when this is not a kit.
  List<ObjectSlot> slotsOf(MeshModel mesh) {
    _measureVariants(mesh);
    return _slots.length >= modularKitMinimumSlots ? _slots : const [];
  }

  /// The nodes the current slot choice leaves out, or null for the whole file.
  Uint8List? hiddenObjectsOf(MeshModel mesh) {
    final slots = slotsOf(mesh);
    if (!slotsApplied || slots.isEmpty) return null;
    return hiddenObjectsFor(
      objectCount: mesh.objectNames.length,
      slots: slots,
      choice: [for (final slot in slots) slotChoice[slot.key] ?? 0],
    );
  }

  /// How many of the file's faces [hidden] leaves on screen.
  int shownFaceCount(MeshModel mesh, Uint8List? hidden) {
    if (hidden == null) return mesh.faces.length;
    var shown = mesh.faces.length;
    final limit = math.min(hidden.length, _objectFaceCounts.length);
    for (var i = 0; i < limit; i += 1) {
      if (hidden[i] != 0) shown -= _objectFaceCounts[i];
    }
    return shown;
  }

  /// The grid mode a file asks for by its shape, before the user says.
  VariantGridMode naturalVariantMode(MeshModel mesh) {
    _measureVariants(mesh);
    if (_stackedByObject) return VariantGridMode.object;
    if (_stackedByMaterial) return VariantGridMode.material;
    return VariantGridMode.texture;
  }

  bool useBaseTexture = true;
  bool useNormalMaps = true;
  bool useEmissiveMaps = true;
  bool useSpecular = true;
  bool interacting = false;
  Timer? _interactionTimer;

  /// Marks the camera as moving, and settles shortly after the last change so
  /// the view can re-render sharp.
  void _touchInteraction() {
    if (!interacting) setState(() => interacting = true);
    _interactionTimer?.cancel();
    _interactionTimer = Timer(const Duration(milliseconds: 180), () {
      if (mounted) setState(() => interacting = false);
    });
  }

  Future<MeshModel> _loadCurrentMesh() async {
    final mesh = await MeshLoadCache.load(
      widget.asset,
      allAssets: widget.allAssets,
      fallbackCheckerSquareSize: checkerSquareSize,
    );
    final chosen = chosenTexturePath;
    // Not cached: the cache is keyed on the file, and this is the user's
    // choice rather than anything the file said.
    final MeshModel textured;
    if (chosen == null) {
      textured = mesh;
    } else if (chosen == noTextureChoice) {
      // "None" is a decision, and it has to beat the inferred texture the
      // load applied -- otherwise there would be no way to turn a wrong
      // guess off.
      textured = mesh.withMaterials([
        for (final material in mesh.materials) material.withoutBaseTexture(),
      ]);
    } else {
      textured = await applyChosenTexture(mesh, chosen);
    }
    return _dress(textured);
  }

  Future<MeshModel> _dress(MeshModel character) => wornPaths.isEmpty
      ? Future.value(character)
      : dressCharacter(
          character,
          wornPaths: wornPaths,
          allAssets: widget.allAssets,
        );

  /// Whether this model is the one clips are played on.
  bool get _isAnimationCharacter =>
      AnimationCharacter.instance.path.value == widget.asset.path;

  /// Puts a piece on or takes it off.
  ///
  /// One piece per body part is the rule, because that is what a body has
  /// room for: choosing a second helmet replaces the first. Shift held keeps
  /// the first as well, for the cases where two pieces genuinely share a
  /// socket -- a beard under a mask.
  void _toggleAttachment(AssetItem asset) {
    final keyboard = HardwareKeyboard.instance;
    final keepOthers = keyboard.isShiftPressed || keyboard.isControlPressed;
    setState(() {
      if (wornPaths.remove(asset.path)) {
        // Taken off.
      } else {
        if (!keepOthers) {
          final point = attachPointFor(asset.name)?.name;
          wornPaths.removeWhere((path) {
            final name = path.split(RegExp(r'[/\\]')).last;
            return attachPointFor(name)?.name == point;
          });
        }
        wornPaths.add(asset.path);
      }
      _outfitChanged();
    });
  }

  void _outfitChanged() {
    meshFuture = _loadCurrentMesh();
    // The character clips play on wears what it was dressed in here.
    if (_isAnimationCharacter) {
      AnimationCharacter.instance.setWorn(wornPaths);
    }
  }

  @override
  void initState() {
    super.initState();
    if (_isAnimationCharacter) {
      wornPaths.addAll(AnimationCharacter.instance.worn);
    }
    meshFuture = _loadCurrentMesh();
  }

  @override
  void dispose() {
    _interactionTimer?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ModelPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id ||
        oldWidget.catalogRevision != widget.catalogRevision) {
      // A grid mode chosen for one model says nothing about the next, and
      // neither does an outfit: the next character is a different rig --
      // unless it is the animation character, which keeps what it wears.
      variantModeChoice = null;
      _shownMesh = null;
      slotChoice.clear();
      slotsApplied = true;
      wornPaths.clear();
      if (_isAnimationCharacter) {
        wornPaths.addAll(AnimationCharacter.instance.worn);
      }
      meshFuture = _loadCurrentMesh();
      camera.reset();
      uvSetOverride = null;
      // A texture chosen for one model means nothing for the next.
      chosenTexturePath = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: ColoredBox(
        color: const Color(0xffe9edf3),
        child: FutureBuilder<MeshModel>(
          future: meshFuture,
          builder: (context, snapshot) {
            // Dressing or re-texturing a model replaces the future, and the
            // spinner that used to fill that gap threw away the whole view --
            // the camera held, but the grid, the panel and its scroll position
            // all came back from scratch. The last mesh stands in until the
            // next is ready. A different model starts from nothing, since
            // showing the previous one would be showing the wrong thing.
            final mesh = snapshot.data ?? (snapshot.hasError ? null : _shownMesh);
            if (mesh == null &&
                snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'Model failed to load:\n${snapshot.error}',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.black54),
                  ),
                ),
              );
            }
            _shownMesh = mesh!;
            if (mesh.isAnimationOnly) {
              return AnimationClipPreview(
                mesh: mesh,
                allAssets: widget.allAssets,
                clipPath: widget.asset.path,
              );
            }
            final variants = textureVariantsOf(mesh);
            final cellCounts = {
              VariantGridMode.texture: variants.length,
              VariantGridMode.material: mesh.materials.length,
              VariantGridMode.object: mesh.objectNames.length,
            };
            final availableModes = [
              for (final mode in VariantGridMode.values)
                if (cellCounts[mode]! > 1) mode,
            ];
            // Textures are what "variants" means to almost every model
            // here, so that is the default -- except for a file that turns out
            // to be several whole models in one, where taking it apart along
            // whichever seam actually separates them is the entire point.
            final wantedVariantMode =
                variantModeChoice ?? naturalVariantMode(mesh);
            final effectiveVariantMode = availableModes.contains(wantedVariantMode)
                ? wantedVariantMode
                : availableModes.firstOrNull ?? VariantGridMode.texture;
            final variantCells = cellCounts[effectiveVariantMode]!;

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // The controls used to float over the model, which put
                // them exactly where you want to look. A real bar above
                // the viewport costs a little height and covers nothing.
                ModelToolbarBar(
                  children: [
                    if (variantCells > 1)
                      FilterChip(
                        avatar: const Icon(Icons.grid_view, size: 16),
                        label: Text('Variants ($variantCells)'),
                        selected: showVariantGrid,
                        onSelected: (next) =>
                            setState(() => showVariantGrid = next),
                      ),
                    // Only worth asking when the answers differ. A character
                    // has palettes and one material; a stacked file has a
                    // dozen bodies and one palette.
                    if (showVariantGrid && availableModes.length > 1)
                      SegmentedButton<VariantGridMode>(
                        segments: [
                          for (final mode in availableModes)
                            ButtonSegment(
                              value: mode,
                              label: Text(
                                switch (mode) {
                                  VariantGridMode.texture =>
                                    'By texture (${cellCounts[mode]})',
                                  VariantGridMode.material =>
                                    'By material (${cellCounts[mode]})',
                                  VariantGridMode.object =>
                                    'By object (${cellCounts[mode]})',
                                },
                              ),
                            ),
                        ],
                        selected: {effectiveVariantMode},
                        showSelectedIcon: false,
                        onSelectionChanged: (next) =>
                            setState(() => variantModeChoice = next.first),
                      ),
                    if (slotsOf(mesh).isNotEmpty)
                      FilterChip(
                        avatar: const Icon(Icons.tune, size: 16),
                        label: Text('Slots (${slotsOf(mesh).length})'),
                        selected: showSlots,
                        onSelected: (next) => setState(() => showSlots = next),
                      ),
                    if (attachmentsFor(mesh).isNotEmpty)
                      FilterChip(
                        avatar: const Icon(Icons.checkroom, size: 16),
                        label: Text(
                          wornPaths.isEmpty
                              ? 'Attachments (${attachmentsFor(mesh).length})'
                              : 'Attachments (${wornPaths.length} on)',
                        ),
                        selected: showAttachments,
                        onSelected: (next) =>
                            setState(() => showAttachments = next),
                      ),
                    if (mesh.skin != null)
                      ValueListenableBuilder<String?>(
                        valueListenable: AnimationCharacter.instance.path,
                        builder: (context, chosen, _) =>
                            AnimationCharacterButton(
                              isChosen: chosen == widget.asset.path,
                              onPressed: () => AnimationCharacter.instance.set(
                                chosen == widget.asset.path
                                    ? null
                                    : widget.asset.path,
                                rig: widget.asset.rigFamily,
                                signature: widget.asset.rigSignature,
                                wearing: wornPaths,
                              ),
                            ),
                      ),
                    SegmentedButton<RenderMode>(
                      segments: const [
                        ButtonSegment(
                          value: RenderMode.textured,
                          label: Text('Textured'),
                        ),
                        ButtonSegment(
                          value: RenderMode.solid,
                          label: Text('Solid'),
                        ),
                        ButtonSegment(
                          value: RenderMode.wireframe,
                          label: Text('Wireframe'),
                        ),
                      ],
                      selected: {renderMode},
                      onSelectionChanged: (selection) {
                        if (selection.isEmpty) return;
                        setState(() => renderMode = selection.first);
                      },
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: .9),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.black12),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('Light'),
                          const SizedBox(width: 8),
                          DropdownButtonHideUnderline(
                            child: DropdownButton<LightingMode>(
                              value: lightingMode,
                              isDense: true,
                              items: const [
                                DropdownMenuItem(
                                  value: LightingMode.corner,
                                  child: Text('Corner'),
                                ),
                                DropdownMenuItem(
                                  value: LightingMode.top,
                                  child: Text('Top'),
                                ),
                                DropdownMenuItem(
                                  value: LightingMode.unlit,
                                  child: Text('Unlit'),
                                ),
                              ],
                              onChanged: (next) {
                                if (next == null) return;
                                setState(() => lightingMode = next);
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: .9),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.black12),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('Hide back faces'),
                          Switch(
                            value: cullBackFaces,
                            onChanged: (next) =>
                                setState(() => cullBackFaces = next),
                          ),
                        ],
                      ),
                    ),
                    // Only shown when there is a normal map to apply: an
                    // inert control invites the question "why is nothing
                    // happening".
                    if (renderMode == RenderMode.textured) ...[
                      TexturePickerButton(
                        candidates: findNearbyTextures(
                          widget.asset,
                          widget.allAssets,
                        ),
                        chosenPath: chosenTexturePath,
                        inferred: inferredTextureSourceOf(mesh),
                        inferredName: mesh.materials
                            .map((m) => m.textureName)
                            .firstWhere(
                              (name) => name.isNotEmpty,
                              orElse: () => '',
                            ),
                        onChosen: (path) => setState(() {
                          chosenTexturePath = path;
                          meshFuture = _loadCurrentMesh();
                        }),
                      ),
                      ShadingChannelPanel(
                        channels: [
                          if (mesh.materials.any(
                            (material) => material.texturePixels != null,
                          ))
                            ShadingChannel(
                              label: 'Base texture',
                              value: useBaseTexture,
                              onChanged: (next) =>
                                  setState(() => useBaseTexture = next),
                            ),
                          if (mesh.materials.any(
                            (material) => material.hasNormalMap,
                          ))
                            ShadingChannel(
                              label: 'Normal map',
                              value: useNormalMaps,
                              onChanged: (next) =>
                                  setState(() => useNormalMaps = next),
                            ),
                          if (mesh.materials.any(
                            (material) => material.hasEmissiveMap,
                          ))
                            ShadingChannel(
                              label: 'Emissive',
                              value: useEmissiveMaps,
                              onChanged: (next) =>
                                  setState(() => useEmissiveMaps = next),
                            ),
                          if (mesh.materials.any(
                            (material) => material.specularFactor > 0,
                          ))
                            ShadingChannel(
                              label: 'Specular',
                              value: useSpecular,
                              onChanged: (next) =>
                                  setState(() => useSpecular = next),
                            ),
                        ],
                      ),
                    ],
                    if (mesh.availableUvSets.length > 1) ...[
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: .9),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.black12),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('UV set'),
                            const SizedBox(width: 8),
                            DropdownButtonHideUnderline(
                              child: DropdownButton<String>(
                                value: uvSetOverride ?? '',
                                isDense: true,
                                items: [
                                  const DropdownMenuItem(
                                    value: '',
                                    child: Text('Material default'),
                                  ),
                                  ...mesh.availableUvSets.map(
                                    (name) => DropdownMenuItem(
                                      value: name,
                                      child: Text(name),
                                    ),
                                  ),
                                ],
                                onChanged: (next) {
                                  setState(() {
                                    uvSetOverride = switch (next) {
                                      null || '' => null,
                                      _ => next,
                                    };
                                  });
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: .9),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.black12),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('Fallback'),
                          const SizedBox(width: 8),
                          DropdownButtonHideUnderline(
                            child: DropdownButton<int>(
                              value: checkerSquareSize,
                              isDense: true,
                              items: const [4, 8, 16, 32, 64]
                                  .map(
                                    (size) => DropdownMenuItem<int>(
                                      value: size,
                                      child: Text('${size}px square'),
                                    ),
                                  )
                                  .toList(),
                              onChanged: (next) {
                                if (next == null || next == checkerSquareSize) {
                                  return;
                                }
                                setState(() {
                                  checkerSquareSize = next;
                                  meshFuture = _loadCurrentMesh();
                                });
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (showSlots && slotsOf(mesh).isNotEmpty)
                  SlotPickerPanel(
                    slots: slotsOf(mesh),
                    objectNames: mesh.objectNames,
                    choice: slotChoice,
                    applied: slotsApplied,
                    onChoose: (key, index) =>
                        setState(() => slotChoice[key] = index),
                    onApplied: (next) => setState(() => slotsApplied = next),
                    onReset: () => setState(() => slotChoice.clear()),
                  ),
                if (showAttachments && mesh.skeleton != null)
                  AttachmentPanel(
                    candidates: attachmentsFor(mesh),
                    skeleton: mesh.skeleton!,
                    worn: wornPaths,
                    onToggle: _toggleAttachment,
                    onClear: () => setState(() {
                      wornPaths.clear();
                      _outfitChanged();
                    }),
                  ),
                Expanded(
                  child: ViewportController(
                    camera: camera,
                    onChanged: () {
                      _touchInteraction();
                      setState(() {});
                    },
                    child: Stack(
                        children: [
                          Positioned.fill(
                            // Wireframe is lines only, where per-pixel depth
                            // buys nothing; everything filled goes through the
                            // rasteriser so interpenetrating and coplanar faces
                            // resolve correctly.
                            child: showVariantGrid && variantCells > 1
                                ? (effectiveVariantMode ==
                                          VariantGridMode.texture
                                      ? TextureVariantGrid(
                                          mesh: mesh,
                                          variants: variants,
                                          yaw: yaw,
                                          pitch: pitch,
                                          zoom: zoom,
                                          renderMode: renderMode,
                                          lightingMode: lightingMode,
                                          cullBackFaces: cullBackFaces,
                                          interacting: interacting,
                                          uvSetOverride: uvSetOverride,
                                        )
                                      : CellVariantGrid(
                                          mesh: mesh,
                                          cells:
                                              effectiveVariantMode ==
                                                  VariantGridMode.object
                                              ? CellVariantGrid.byObject(mesh)
                                              : CellVariantGrid.byMaterial(
                                                  mesh,
                                                ),
                                          yaw: yaw,
                                          pitch: pitch,
                                          zoom: zoom,
                                          renderMode: renderMode,
                                          lightingMode: lightingMode,
                                          cullBackFaces: cullBackFaces,
                                          interacting: interacting,
                                          uvSetOverride: uvSetOverride,
                                        ))
                                : renderMode == RenderMode.wireframe
                                ? CustomPaint(
                                    painter: MeshPainter(
                                      mesh: mesh,
                                      yaw: yaw,
                                      pitch: pitch,
                                      zoom: zoom,
                                      panX: panX,
                                      panY: panY,
                                      renderMode: renderMode,
                                      uvSetOverride: uvSetOverride,
                                      lightingMode: lightingMode,
                                      cullBackFaces: cullBackFaces,
                                      hiddenObjects: hiddenObjectsOf(mesh),
                                      // Wireframe draws no surface, so the
                                      // shading channels do not apply to it.
                                      useNormalMaps: useNormalMaps,
                                    ),
                                  )
                                : RasterModelView(
                                    mesh: mesh,
                                    yaw: yaw,
                                    pitch: pitch,
                                    zoom: zoom,
                                    panX: panX,
                                    panY: panY,
                                    renderMode: renderMode,
                                    lightingMode: lightingMode,
                                    cullBackFaces: cullBackFaces,
                                    useBaseTexture: useBaseTexture,
                                    useNormalMaps: useNormalMaps,
                                    useEmissiveMaps: useEmissiveMaps,
                                    useSpecular: useSpecular,
                                    uvSetOverride: uvSetOverride,
                                    hiddenObjects: hiddenObjectsOf(mesh),
                                    interacting: interacting,
                                  ),
                          ),
                          Align(
                            alignment: Alignment.bottomLeft,
                            child: Container(
                              margin: const EdgeInsets.all(12),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.white.withValues(alpha: .86),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Builder(
                                builder: (context) {
                                  final total = mesh.faces.length;
                                  final shown = shownFaceCount(
                                    mesh,
                                    hiddenObjectsOf(mesh),
                                  );
                                  final capped = shown > maxRenderedFaces;
                                  final summary =
                                      '${mesh.name} · ${mesh.vertices.length} verts · $total faces';
                                  // Hiding geometry is never silent, slots
                                  // included: say how much is on screen.
                                  final assembled = shown == total
                                      ? ''
                                      : ' · assembled: $shown faces';
                                  if (!capped) return Text('$summary$assembled');
                                  return Text(
                                    '$summary$assembled · face cap: showing '
                                    '$maxRenderedFaces nearest',
                                    style: const TextStyle(
                                      color: Color(0xffb3540a),
                                      fontWeight: FontWeight.w600,
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ],
                      ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// Shown for an FBX that carries a skeleton and curves but no geometry. There
/// is nothing to draw, so report what the file actually holds instead of
/// showing an import error.
/// Draws one pose of a rig: a line from every bone to its parent.
///
/// The bounds come from the whole clip rather than the current frame, so the
/// figure does not breathe in and out as it plays.
class SkeletonPainter extends CustomPainter {
  SkeletonPainter({
    required this.skeleton,
    required this.frame,
    required this.yaw,
  });

  final SkeletonAnimation skeleton;
  final int frame;

  /// Rotation about the vertical axis, in radians.
  final double yaw;

  @override
  void paint(Canvas canvas, Size size) {
    if (frame < 0 || frame >= skeleton.frameCount) return;
    final positions = skeleton.positions[frame];
    final bounds = skeleton.bounds;

    final spanX = math.max(bounds.maxX - bounds.minX, 0.001);
    final spanY = math.max(bounds.maxY - bounds.minY, 0.001);
    // Depth rotates into x, so reserve the wider of the two for the scale.
    final scale =
        math.min(size.width / math.max(spanX, spanY), size.height / spanY) *
        0.82;
    final centerX = (bounds.minX + bounds.maxX) / 2;
    final centerY = (bounds.minY + bounds.maxY) / 2;
    final sinYaw = math.sin(yaw);
    final cosYaw = math.cos(yaw);

    Offset project(int bone) {
      final base = bone * 12;
      final x = positions[base + 9] - centerX;
      final y = positions[base + 10] - centerY;
      final z = positions[base + 11];
      final rotated = x * cosYaw + z * sinYaw;
      return Offset(
        size.width / 2 + rotated * scale,
        size.height / 2 - y * scale,
      );
    }

    final bonePaint = Paint()
      ..color = const Color(0xff2f3a4a)
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    final jointPaint = Paint()..color = const Color(0xff4c7fd4);

    for (var i = 0; i < skeleton.bones.length; i += 1) {
      final parent = skeleton.bones[i].parent;
      final point = project(i);
      if (parent >= 0 && parent < skeleton.bones.length) {
        canvas.drawLine(project(parent), point, bonePaint);
      }
      canvas.drawCircle(point, 2.2, jointPaint);
    }
  }

  @override
  bool shouldRepaint(covariant SkeletonPainter oldDelegate) =>
      oldDelegate.frame != frame ||
      oldDelegate.yaw != yaw ||
      !identical(oldDelegate.skeleton, skeleton);
}

/// Plays a clip's rig: drag to turn, scrub to a frame, or let it run.
class SkeletonPlayer extends StatefulWidget {
  const SkeletonPlayer({
    required this.skeleton,
    this.characterPath,
    this.allAssets = const [],
    this.clipPath = '',
    super.key,
  });

  final SkeletonAnimation skeleton;

  /// The model to play this clip on. Null falls back to the stick figure.
  final String? characterPath;
  final List<AssetItem> allAssets;
  final String clipPath;

  @override
  State<SkeletonPlayer> createState() => _SkeletonPlayerState();
}

/// Which frame of a [frameCount]-frame clip at [frameRate] is showing
/// after [elapsed] of playback.
///
/// Top level and pure so the playback rate can be tested without a window.
int animationFrameAt(
  Duration elapsed, {
  required int frameCount,
  required double frameRate,
}) {
  if (frameCount <= 1) return 0;
  final rate = frameRate <= 0 ? 30.0 : frameRate;
  // Loop: a locomotion clip is meant to be watched repeatedly.
  return ((elapsed.inMicroseconds / 1e6) * rate).floor() % frameCount;
}

class _SkeletonPlayerState extends State<SkeletonPlayer>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _elapsed = Duration.zero;
  bool _playing = true;
  final ViewportCamera _camera = ViewportCamera(yaw: 0.4, pitch: 0);
  MeshModel? _character;
  String? _characterError;
  RasterScene? _restScene;
  Float32List? _posedPositions;
  RetargetPlan? _plan;
  Float32List? _boneWorld;
  String? _retargetNote;

  /// The character's scene with this frame's positions written into it.
  ///
  /// Both the scene and the position buffer are built once and reused: the
  /// triangle and material tables do not change as a clip plays, and
  /// reallocating them every frame is what made playback stutter.
  RasterScene _poseScene(
    MeshModel character,
    SkeletonAnimation clip,
    int frame,
  ) {
    final scene = _restScene ??= RasterScene.fromMesh(character);
    final buffer = _posedPositions ??= Float32List(
      character.vertices.length * 3,
    );
    poseSkinnedPositions(
      character: character,
      clip: clip,
      frame: frame,
      out: buffer,
      plan: _plan,
      boneWorld: _boneWorld,
    );
    return scene.withPositions(buffer);
  }

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      if (!_playing) return;
      // A 30 fps clip on a 60 Hz display puts every second tick on the frame
      // already drawn, and redrawing it is not free: the build skins every
      // vertex of the character and then rasterises the whole pane, both on
      // this isolate. Let the clock run on without a rebuild instead.
      if (_frameAt(elapsed) == _frame) {
        _elapsed = elapsed;
        return;
      }
      setState(() => _elapsed = elapsed);
    })..start();
    // The outfit can change while a clip is open -- a helmet put on in the
    // model preview -- and the character here has to be re-dressed to match.
    AnimationCharacter.instance.outfitRevision.addListener(_onOutfitChanged);
    _loadCharacter();
  }

  void _onOutfitChanged() {
    if (!mounted) return;
    // Everything derived from the old mesh: a dressed character has more
    // vertices, so a cached scene or position buffer would be the wrong size.
    _character = null;
    _characterError = null;
    _restScene = null;
    _posedPositions = null;
    _plan = null;
    _boneWorld = null;
    _retargetNote = null;
    _loadCharacter();
  }

  @override
  void didUpdateWidget(covariant SkeletonPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.characterPath != widget.characterPath ||
        !identical(oldWidget.skeleton, widget.skeleton)) {
      _character = null;
      _characterError = null;
      _restScene = null;
      _posedPositions = null;
      _plan = null;
      _boneWorld = null;
      _retargetNote = null;
      _loadCharacter();
    }
  }

  /// Works out how to drive this character with this clip.
  ///
  /// Rigs that agree are posed by the clip directly. Rigs that do not are
  /// retargeted through a reference character shipped beside the clip; without
  /// one there is nothing to correct against, so the character stays in its
  /// bind pose rather than being torn apart.
  Future<void> _buildPlan(MeshModel character) async {
    final rest = character.skeleton;
    if (rest == null) return;
    // A character with no bones in common with the clip cannot be driven by it
    // at all; say so rather than showing a bind pose with no explanation.
    if (!rigMatch(rest, widget.skeleton)) {
      _plan = null;
      _boneWorld = null;
      _retargetNote =
          'This clip is for a different skeleton, so it cannot move this '
          'character. Look for clips beside it built for the same rig.';
      return;
    }

    final difference = rigAxisDifference(rest, widget.skeleton);
    if (difference <= maxDirectPoseAngle) {
      _plan = null;
      _boneWorld = null;
      _retargetNote = null;
      return;
    }

    // Measure every candidate against the clip and take the closest. This
    // pack ships a Polygon and a Sidekick character side by side, and the
    // clip was authored against exactly one of them; choosing by name picked
    // whichever sorted first, which corrected half the clips against a rig
    // they were never made for.
    // The reference is the clip's own rig in a T-pose, so it is chosen by how
    // many bones it shares with the clip -- not by how close its pose is. The
    // pack ships a Polygon and a Sidekick character with no bones in common,
    // and the clip belongs to exactly one of them.
    SkeletonAnimation? reference;
    AssetItem? referenceAsset;
    var bestOverlap = 0;
    for (final candidate in findClipReferenceCharacters(
      widget.clipPath,
      widget.allAssets,
      clipRig: rigFamilyOfSkeleton(widget.skeleton),
    )) {
      try {
        final candidateMesh = await MeshLoadCache.load(
          candidate,
          allAssets: widget.allAssets,
        );
        final candidateRig = candidateMesh.skeleton;
        if (candidateRig == null) continue;
        // The last word on what a file is belongs to the file. A clip has a
        // skeleton and would score a perfect bone overlap, but its rest pose
        // is wherever the animator left it, so correcting against one leaves
        // the character standing in its bind. Only a bound character has skin.
        if (candidateMesh.skin == null) continue;
        final shared = rigBoneOverlap(candidateRig, widget.skeleton);
        if (shared > bestOverlap) {
          bestOverlap = shared;
          reference = candidateRig;
          referenceAsset = candidate;
        }
      } catch (error) {
        fbxLog('Could not load the reference rig ${candidate.name}: $error');
      }
    }
    if (bestOverlap < minimumRigOverlap) {
      reference = null;
      referenceAsset = null;
    }

    _plan = RetargetPlan.build(
      characterRest: rest,
      clip: widget.skeleton,
      sourceReference: reference,
    );
    _boneWorld = Float32List(rest.bones.length * 12);
    _retargetNote = reference == null
        ? 'This rig sits ${difference.round()}° from the clip and no '
              'matching reference character was found beside it, so only its '
              'own bind pose can be shown.'
        : 'Retargeted through ${referenceAsset!.name}: this rig sits '
              '${difference.round()}° from the clip.';
  }

  Future<void> _loadCharacter() async {
    final path = widget.characterPath;
    if (path == null) return;
    AssetItem? asset;
    for (final candidate in widget.allAssets) {
      if (candidate.path == path) {
        asset = candidate;
        break;
      }
    }
    if (asset == null) {
      setState(
        () => _characterError =
            'The chosen character is not in the '
            'catalog any more.',
      );
      return;
    }
    try {
      final bare = await MeshLoadCache.load(asset, allAssets: widget.allAssets);
      if (!mounted) return;
      if (bare.skin == null) {
        setState(() {
          _character = null;
          _characterError =
              '${asset!.name} has no skin weights, so a clip cannot move it.';
        });
        return;
      }
      // Wearing what it was dressed in. The pieces are skinned to their
      // sockets, so from here on the clip moves them like any other part.
      final mesh = await dressCharacter(
        bare,
        wornPaths: AnimationCharacter.instance.worn,
        allAssets: widget.allAssets,
      );
      if (!mounted) return;
      await _buildPlan(mesh);
      if (!mounted) return;
      setState(() {
        _character = mesh;
        _characterError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _characterError = 'Could not load the character: $error');
    }
  }

  @override
  void dispose() {
    AnimationCharacter.instance.outfitRevision.removeListener(_onOutfitChanged);
    _ticker.dispose();
    super.dispose();
  }

  int get _frame => _frameAt(_elapsed);

  int _frameAt(Duration elapsed) => animationFrameAt(
    elapsed,
    frameCount: widget.skeleton.frameCount,
    frameRate: widget.skeleton.frameRate,
  );

  /// Parks playback on one frame. Scrubbing implies pausing.
  void _seek(int frame) {
    final rate = widget.skeleton.frameRate <= 0
        ? 30.0
        : widget.skeleton.frameRate;
    setState(() {
      _playing = false;
      _elapsed = Duration(microseconds: (frame / rate * 1e6).round());
    });
  }

  @override
  Widget build(BuildContext context) {
    final skeleton = widget.skeleton;
    final frame = _frame;
    final character = _character;
    return Column(
      children: [
        if (_retargetNote != null && _characterError == null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Text(
              _retargetNote!,
              style: const TextStyle(fontSize: 12, color: Colors.black54),
            ),
          ),
        if (_characterError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Text(
              _characterError!,
              style: const TextStyle(fontSize: 12, color: Color(0xffb3261e)),
            ),
          ),
        Expanded(
          child: ViewportController(
            camera: _camera,
            onChanged: () => setState(() {}),
            child: character == null
                ? CustomPaint(
                    painter: SkeletonPainter(
                      skeleton: skeleton,
                      frame: frame,
                      yaw: _camera.yaw,
                    ),
                    child: const SizedBox.expand(),
                  )
                : RasterModelView(
                    mesh: character,
                    sceneOverride: _poseScene(character, skeleton, frame),
                    sceneRevision: frame,
                    yaw: _camera.yaw,
                    pitch: _camera.pitch,
                    zoom: _camera.zoom,
                    panX: _camera.panX,
                    panY: _camera.panY,
                    renderMode: RenderMode.textured,
                    lightingMode: LightingMode.corner,
                    cullBackFaces: false,
                    useBaseTexture: true,
                    useNormalMaps: true,
                    useEmissiveMaps: true,
                    useSpecular: true,
                    // Every frame is a new mesh, so never wait on an isolate
                    // round trip for a sharp one.
                    interacting: true,
                  ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(
            children: [
              IconButton(
                tooltip: _playing ? 'Pause' : 'Play',
                icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                onPressed: () => setState(() {
                  if (_playing) {
                    _playing = false;
                  } else {
                    // Resume from where the scrub left off rather than
                    // jumping back to whatever the ticker has counted to.
                    _playing = true;
                  }
                }),
              ),
              Expanded(
                child: Slider(
                  value: frame.toDouble(),
                  max: math.max(1, skeleton.frameCount - 1).toDouble(),
                  divisions: math.max(1, skeleton.frameCount - 1),
                  label: 'Frame $frame',
                  onChanged: (value) => _seek(value.round()),
                ),
              ),
              SizedBox(
                width: 96,
                child: Text(
                  '${frame + 1} / ${skeleton.frameCount}',
                  textAlign: TextAlign.right,
                  style: const TextStyle(fontSize: 12, color: Colors.black54),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class AnimationClipPreview extends StatelessWidget {
  const AnimationClipPreview({
    required this.mesh,
    this.allAssets = const [],
    this.clipPath = '',
    this.auditionCharacterPath,
    super.key,
  });

  final MeshModel mesh;

  /// Needed to find the chosen character, which lives elsewhere in the catalog.
  final List<AssetItem> allAssets;

  /// Where this clip came from, so its reference rig can be found beside it.
  final String clipPath;

  /// Play on this character instead of the chosen one, for one audition.
  ///
  /// Set from a pairing list. It deliberately does not touch
  /// [AnimationCharacter]: trying a clip on a model is a look, not a
  /// decision, and silently replacing the character the user chose would be
  /// a change they never asked for and would have to undo.
  final String? auditionCharacterPath;

  String get _duration {
    if (mesh.durationSeconds <= 0) return 'unknown';
    return '${mesh.durationSeconds.toStringAsFixed(2)}s';
  }

  @override
  Widget build(BuildContext context) {
    final skeleton = mesh.skeleton;
    if (skeleton != null) {
      return Column(
        children: [
          Expanded(
            child: auditionCharacterPath != null
                ? SkeletonPlayer(
                    skeleton: skeleton,
                    characterPath: auditionCharacterPath,
                    allAssets: allAssets,
                    clipPath: clipPath,
                  )
                : ValueListenableBuilder<String?>(
                    valueListenable: AnimationCharacter.instance.path,
                    builder: (context, characterPath, _) => SkeletonPlayer(
                      skeleton: skeleton,
                      characterPath: characterPath,
                      allAssets: allAssets,
                      clipPath: clipPath,
                    ),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Text(
              '${skeleton.bones.length} bones · $_duration · '
              '${mesh.animationNames.join(", ")}',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, color: Colors.black54),
            ),
          ),
        ],
      );
    }
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.directions_run, size: 56, color: Colors.black54),
            const SizedBox(height: 12),
            const Text(
              'Animation clip',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'This FBX contains animation and skeleton data, with no mesh to '
              'draw.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.black.withValues(alpha: .6)),
            ),
            const SizedBox(height: 16),
            DecoratedBox(
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: .8),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.black12),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    DetailRow(
                      label: 'Takes',
                      value: mesh.animationStacks.toString(),
                    ),
                    DetailRow(label: 'Bones', value: mesh.boneCount.toString()),
                    DetailRow(label: 'Length', value: _duration),
                    if (mesh.animationNames.isNotEmpty)
                      DetailRow(
                        label: 'Clip names',
                        value: mesh.animationNames.join(', '),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              'Playback is not implemented yet.',
              style: TextStyle(color: Colors.black.withValues(alpha: .45)),
            ),
          ],
        ),
      ),
    );
  }
}

/// Turns a [RasterResult] into an image the widget layer can draw.
Future<ui.Image> imageFromRaster(RasterResult raster) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    raster.pixels,
    raster.width,
    raster.height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

/// Shows a mesh rendered by the depth-buffered rasteriser.
///
/// Rasterising costs tens of milliseconds, so while the camera is moving this
/// renders at half resolution and sharpens once you stop. The previous frame
/// stays on screen in the meantime rather than flashing empty.
class RasterModelView extends StatefulWidget {
  const RasterModelView({
    required this.mesh,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.renderMode,
    required this.lightingMode,
    required this.cullBackFaces,
    required this.useBaseTexture,
    required this.useNormalMaps,
    required this.useEmissiveMaps,
    required this.useSpecular,
    required this.interacting,
    this.sceneOverride,
    this.sceneRevision,
    this.visibleMaterial = -1,
    this.visibleObject = -1,
    this.hiddenObjects,
    this.uvSetOverride,
    this.panX = 0,
    this.panY = 0,
    super.key,
  });

  final MeshModel mesh;
  final double yaw;
  final double pitch;
  final double zoom;
  final RenderMode renderMode;
  final LightingMode lightingMode;
  final bool cullBackFaces;
  final bool useBaseTexture;
  final bool useNormalMaps;
  final bool useEmissiveMaps;
  final bool useSpecular;

  /// True while the user is dragging or zooming.
  final bool interacting;
  final String? uvSetOverride;

  /// A prebuilt scene to draw instead of flattening [mesh].
  ///
  /// Animation supplies this: only the vertex positions change per frame, and
  /// rebuilding the triangle and material tables 30 times a second is most of
  /// the cost of playback.
  final RasterScene? sceneOverride;

  /// Changes when [sceneOverride] holds different positions, so the frame
  /// cache can tell one pose from the next.
  final Object? sceneRevision;

  /// Restrict drawing to one material; negative draws all of them.
  final int visibleMaterial;

  /// Restrict drawing to one of the file's nodes; negative draws all of them.
  final int visibleObject;

  /// See [RasterRequest.hiddenObjects].
  final Uint8List? hiddenObjects;

  /// See [RasterRequest.panX].
  final double panX;
  final double panY;

  @override
  State<RasterModelView> createState() => _RasterModelViewState();
}

class _RasterModelViewState extends State<RasterModelView> {
  ui.Image? _image;
  RasterScene? _scene;
  String? _sceneKey;
  String? _renderedKey;
  bool _rendering = false;
  Size _lastSize = Size.zero;

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  String _keyFor(Size size, double scale) => [
    // Named rather than hashed: `identityHashCode` can be handed out again
    // for a different mesh once the first is collected, and this key decides
    // whether the image on screen still matches the model.
    sceneNameFor(widget.mesh, widget.uvSetOverride),
    widget.yaw.toStringAsFixed(4),
    widget.pitch.toStringAsFixed(4),
    widget.zoom.toStringAsFixed(4),
    widget.renderMode.name,
    widget.lightingMode.name,
    widget.cullBackFaces,
    widget.useBaseTexture,
    widget.useNormalMaps,
    widget.useEmissiveMaps,
    widget.useSpecular,
    widget.sceneRevision ?? '',
    widget.visibleMaterial,
    widget.visibleObject,
    hiddenObjectsDigest(widget.hiddenObjects),
    widget.panX,
    widget.panY,
    widget.uvSetOverride ?? '',
    size.width.round(),
    size.height.round(),
    scale,
  ].join('|');

  Future<void> _render(Size size) async {
    if (_rendering || size.isEmpty) return;
    // Coarse while the camera moves, sharp once it settles.
    final scale = widget.interacting ? 0.5 : 1.0;
    final key = _keyFor(size, scale);
    if (key == _renderedKey) return;

    _rendering = true;
    try {
      final width = math.max(1, (size.width * scale).round());
      final height = math.max(1, (size.height * scale).round());

      // Flattening the mesh is the expensive part of setup, so keep it per
      // mesh rather than per frame. Animation hands us a scene it already
      // holds, whose positions it swaps in place.
      final override = widget.sceneOverride;
      String? sceneKey;
      if (override == null) {
        sceneKey = sceneNameFor(widget.mesh, widget.uvSetOverride);
        if (_scene == null || _sceneKey != sceneKey) {
          _scene = RasterScene.fromMesh(
            widget.mesh,
            uvSetOverride: widget.uvSetOverride,
          );
          _sceneKey = sceneKey;
        }
      }

      final request = RasterRequest(
        scene: override ?? _scene!,
        yaw: widget.yaw,
        pitch: widget.pitch,
        zoom: widget.zoom,
        width: width,
        height: height,
        renderMode: widget.renderMode,
        lightingMode: widget.lightingMode,
        cullBackFaces: widget.cullBackFaces,
        visibleMaterial: widget.visibleMaterial,
        visibleObject: widget.visibleObject,
        hiddenObjects: widget.hiddenObjects,
        panX: widget.panX,
        panY: widget.panY,
        useBaseTexture: widget.useBaseTexture,
        useNormalMaps: widget.useNormalMaps,
        useEmissiveMaps: widget.useEmissiveMaps,
        useSpecular: widget.useSpecular,
      );

      // Every frame goes to the worker, coarse ones included. They used to be
      // drawn here, on the grounds that spawning an isolate for one costs more
      // than it saves -- true of [rasterizeSceneInIsolate], which spawns one
      // per call, and the reason this is a worker that stays alive instead.
      // Drawing them here meant each frame of a drag was time the window could
      // not lay out, paint, or read the mouse, and it is 8 ms for an ordinary
      // kit model and 36-47 ms for the large meshes in this library.
      //
      // An animated scene is the exception: its positions are replaced in
      // place 30 times a second, so there is no stable scene for the worker to
      // hold and it would have to be sent the geometry every frame.
      final raster = sceneKey == null
          ? rasterizeScene(request)
          : await RenderWorker.shared.render(request, sceneKey: sceneKey);
      final image = await imageFromRaster(raster);
      if (!mounted) {
        image.dispose();
        return;
      }
      setState(() {
        _image?.dispose();
        _image = image;
        _renderedKey = key;
      });
    } finally {
      _rendering = false;
    }
    // The camera may have moved on while this frame was in flight, and a
    // coarse frame has to be followed by a sharp one once movement stops.
    if (mounted &&
        _keyFor(size, widget.interacting ? 0.5 : 1.0) != _renderedKey) {
      unawaited(Future.microtask(() => _render(size)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _lastSize = size;
        WidgetsBinding.instance.addPostFrameCallback((_) => _render(_lastSize));

        final image = _image;
        if (image == null) {
          return const Center(child: CircularProgressIndicator());
        }
        return RawImage(
          image: image,
          width: size.width,
          height: size.height,
          fit: BoxFit.fill,
          // A half-resolution frame stretched to fit reads better smoothed.
          filterQuality: FilterQuality.low,
        );
      },
    );
  }
}

/// A software rasteriser with a depth buffer.
///
/// The canvas painter sorts whole faces by depth and draws them back to front.
/// That cannot resolve geometry that interpenetrates or sits coplanar â€” window
/// frames flush with a wall, roof details flush with a roof â€” because the
/// answer differs *within* a face. Those cases showed up as notches and stray
/// slivers along polygon edges. Depth per pixel is the only thing that fixes
/// it, so this walks the triangles itself and keeps a z value per pixel.
///
/// It also buys two things the canvas path could not do: perspective-correct
/// texture sampling, and per-pixel normal mapping.
class RasterResult {
  const RasterResult({
    required this.pixels,
    required this.width,
    required this.height,
    required this.drawnFaces,
    required this.totalFaces,
  });

  /// RGBA, row major, ready for [ui.decodeImageFromPixels].
  final Uint8List pixels;
  final int width;
  final int height;
  final int drawnFaces;
  final int totalFaces;

  bool get capped => drawnFaces < totalFaces;
}

/// Rasterises [mesh] into an RGBA buffer.
///
/// Pure and synchronous so it can run on a worker isolate; nothing here touches
/// `dart:ui`.
/// A mesh flattened into plain data a worker isolate can be handed.
///
/// [MeshModel] holds a `ui.Image` per material, which cannot cross an isolate
/// boundary. The rasteriser never needed it -- it samples the CPU-side pixel
/// buffers -- so this carries only what shading actually reads, with per-face
/// lookups (material, UV set, vertex tint) resolved up front.
class RasterScene {
  const RasterScene({
    required this.positions,
    required this.triangleIndices,
    required this.triangleMaterial,
    required this.triangleObject,
    required this.triangleUvs,
    required this.triangleHasUv,
    required this.triangleTint,
    required this.materials,
    required this.totalTriangles,
  });

  /// x, y, z per vertex.
  final Float32List positions;

  /// The same scene with different vertex positions.
  ///
  /// Animation replaces the positions 30 times a second and nothing else:
  /// rebuilding the triangle indices, UVs and material table each frame walks
  /// every face and reallocates about a megabyte, which is most of the cost of
  /// a frame. The buffers here are shared, not copied.
  RasterScene withPositions(Float32List replacement) => RasterScene(
    positions: replacement,
    triangleIndices: triangleIndices,
    triangleMaterial: triangleMaterial,
    triangleObject: triangleObject,
    triangleTint: triangleTint,
    triangleUvs: triangleUvs,
    triangleHasUv: triangleHasUv,
    materials: materials,
    totalTriangles: totalTriangles,
  );

  /// Three vertex indices per triangle.
  final Int32List triangleIndices;
  final Int32List triangleMaterial;
  final Int32List triangleObject;

  /// Six values per triangle: u, v for each corner.
  final Float32List triangleUvs;
  final Uint8List triangleHasUv;

  /// Packed 0xRRGGBB vertex tint per triangle, or -1 for none.
  final Int32List triangleTint;

  final List<RasterMaterial> materials;
  final int totalTriangles;

  /// Stands in for a scene the receiver already holds.
  ///
  /// [RenderWorker] puts this in the message instead of the real scene; see
  /// [RasterRequest.withScene]. Rendering it draws nothing, which is the point
  /// -- if a protocol mistake ever let it reach the rasteriser, the frame comes
  /// back empty rather than wrong.
  static final RasterScene placeholder = RasterScene(
    positions: Float32List(0),
    triangleIndices: Int32List(0),
    triangleMaterial: Int32List(0),
    triangleObject: Int32List(0),
    triangleUvs: Float32List(0),
    triangleHasUv: Uint8List(0),
    triangleTint: Int32List(0),
    materials: const [],
    totalTriangles: 0,
  );

  static RasterScene fromMesh(MeshModel mesh, {String? uvSetOverride}) {
    countUiStage('scene flatten');
    final triangles = <int>[];
    final triMaterial = <int>[];
    final triObject = <int>[];
    final triUvs = <double>[];
    final triHasUv = <int>[];
    final triTint = <int>[];

    for (final face in mesh.faces) {
      final indices = face.indices;
      if (indices.length < 3) continue;
      var valid = true;
      for (final index in indices) {
        if (index < 0 || index >= mesh.vertices.length) {
          valid = false;
          break;
        }
      }
      if (!valid) continue;

      final material =
          (face.materialIndex >= 0 &&
              face.materialIndex < mesh.materials.length)
          ? mesh.materials[face.materialIndex]
          : null;
      final uvs = face.uvsFor(uvSetOverride ?? material?.uvSet);
      final hasUv = uvs.length == 3;
      final tint = mesh.averageFaceVertexColor(face);
      final packedTint = tint == null
          ? -1
          : (((tint.r * 255).round() & 0xff) << 16) |
                (((tint.g * 255).round() & 0xff) << 8) |
                ((tint.b * 255).round() & 0xff);

      // Fan triangulation: an OBJ face may be a polygon.
      for (var i = 1; i + 1 < indices.length; i += 1) {
        triangles.addAll([indices[0], indices[i], indices[i + 1]]);
        triMaterial.add(face.materialIndex);
        triObject.add(face.objectIndex);
        triTint.add(packedTint);
        if (hasUv && i == 1) {
          triUvs.addAll([
            uvs[0].x,
            uvs[0].y,
            uvs[1].x,
            uvs[1].y,
            uvs[2].x,
            uvs[2].y,
          ]);
          triHasUv.add(1);
        } else {
          // Only the first triangle of a polygon carries the face's UVs;
          // beyond that there is nothing meaningful to assign.
          triUvs.addAll([0, 0, 0, 0, 0, 0]);
          triHasUv.add(hasUv && indices.length == 3 ? 1 : 0);
        }
      }
    }

    final positions = Float32List(mesh.vertices.length * 3);
    for (var i = 0; i < mesh.vertices.length; i += 1) {
      positions[i * 3] = mesh.vertices[i].x;
      positions[i * 3 + 1] = mesh.vertices[i].y;
      positions[i * 3 + 2] = mesh.vertices[i].z;
    }

    return RasterScene(
      positions: positions,
      triangleIndices: Int32List.fromList(triangles),
      triangleMaterial: Int32List.fromList(triMaterial),
      triangleObject: Int32List.fromList(triObject),
      triangleUvs: Float32List.fromList(triUvs),
      triangleHasUv: Uint8List.fromList(triHasUv),
      triangleTint: Int32List.fromList(triTint),
      materials: [
        for (var i = 0; i < mesh.materials.length; i += 1)
          RasterMaterial.from(mesh, i),
      ],
      totalTriangles: triMaterial.length,
    );
  }
}

class RasterMaterial {
  const RasterMaterial({
    required this.baseArgbTextured,
    required this.baseArgbFlat,
    required this.opacity,
    required this.texturePixels,
    required this.textureWidth,
    required this.textureHeight,
    required this.normalPixels,
    required this.normalWidth,
    required this.normalHeight,
    required this.emissivePixels,
    required this.emissiveWidth,
    required this.emissiveHeight,
    required this.emissiveFactor,
    required this.specularFactor,
    required this.roughness,
    required this.texturesMissing,
  });

  factory RasterMaterial.from(MeshModel mesh, int index) {
    final material = mesh.materials[index];
    int pack(Color color) =>
        (((color.r * 255).round() & 0xff) << 16) |
        (((color.g * 255).round() & 0xff) << 8) |
        ((color.b * 255).round() & 0xff);
    return RasterMaterial(
      baseArgbTextured: pack(mesh.colorForMaterial(index, textured: true)),
      baseArgbFlat: pack(mesh.colorForMaterial(index, textured: false)),
      opacity: mesh.opacityForMaterial(index),
      texturePixels: material.texturePixels,
      textureWidth: material.textureWidth,
      textureHeight: material.textureHeight,
      normalPixels: material.normalPixels,
      normalWidth: material.normalWidth,
      normalHeight: material.normalHeight,
      emissivePixels: material.emissivePixels,
      emissiveWidth: material.emissiveWidth,
      emissiveHeight: material.emissiveHeight,
      emissiveFactor: material.emissiveFactor,
      specularFactor: material.specularFactor,
      roughness: material.roughness,
      texturesMissing: material.texturesMissing,
    );
  }

  final int baseArgbTextured;
  final int baseArgbFlat;
  final double opacity;
  final Uint8List? texturePixels;
  final int textureWidth;
  final int textureHeight;
  final Uint8List? normalPixels;
  final int normalWidth;
  final int normalHeight;
  final Uint8List? emissivePixels;
  final int emissiveWidth;
  final int emissiveHeight;
  final double emissiveFactor;
  final double specularFactor;
  final double roughness;
  final bool texturesMissing;

  bool get hasNormalMap => normalPixels != null && normalWidth > 0;
  bool get hasEmissiveMap => emissivePixels != null && emissiveWidth > 0;

  /// Emissive texel at (u, v) packed 0xRRGGBB, or null.
  int? sampleEmissive(double u, double v) {
    final pixels = emissivePixels;
    if (pixels == null || emissiveWidth <= 0 || emissiveHeight <= 0) {
      return null;
    }
    var fu = u - u.floorToDouble();
    var fv = v - v.floorToDouble();
    if (fu < 0) fu += 1;
    if (fv < 0) fv += 1;
    final x = (fu * (emissiveWidth - 1)).toInt();
    final y = (fv * (emissiveHeight - 1)).toInt();
    final index = (y * emissiveWidth + x) * 4;
    if (index + 2 >= pixels.length) return null;
    return (pixels[index] << 16) | (pixels[index + 1] << 8) | pixels[index + 2];
  }

  Vec3? sampleNormal(double u, double v) {
    final pixels = normalPixels;
    if (pixels == null || normalWidth <= 0 || normalHeight <= 0) return null;
    var fu = u - u.floorToDouble();
    var fv = v - v.floorToDouble();
    if (fu < 0) fu += 1;
    if (fv < 0) fv += 1;
    final x = (fu * (normalWidth - 1)).toInt();
    final y = (fv * (normalHeight - 1)).toInt();
    final index = (y * normalWidth + x) * 4;
    if (index + 2 >= pixels.length) return null;
    return Vec3(
      pixels[index] / 127.5 - 1.0,
      pixels[index + 1] / 127.5 - 1.0,
      pixels[index + 2] / 127.5 - 1.0,
    );
  }
}

/// Rasterises [mesh]. Convenience wrapper: flattens to a [RasterScene] and
/// renders it.
RasterResult rasterizeMesh({
  required MeshModel mesh,
  required double yaw,
  required double pitch,
  required double zoom,
  required int width,
  required int height,
  required RenderMode renderMode,
  required LightingMode lightingMode,
  required bool cullBackFaces,
  bool useBaseTexture = true,
  bool useNormalMaps = true,
  bool useEmissiveMaps = true,
  bool useSpecular = true,
  String? uvSetOverride,
  int backgroundArgb = 0xffe9edf3,
  int maxFaces = maxRenderedFaces,
  int visibleMaterial = -1,
  int visibleObject = -1,
  Uint8List? hiddenObjects,
  double panX = 0,
  double panY = 0,
}) {
  return rasterizeScene(
    RasterRequest(
      scene: RasterScene.fromMesh(mesh, uvSetOverride: uvSetOverride),
      yaw: yaw,
      pitch: pitch,
      zoom: zoom,
      width: width,
      height: height,
      renderMode: renderMode,
      lightingMode: lightingMode,
      cullBackFaces: cullBackFaces,
      useBaseTexture: useBaseTexture,
      useNormalMaps: useNormalMaps,
      useEmissiveMaps: useEmissiveMaps,
      useSpecular: useSpecular,
      backgroundArgb: backgroundArgb,
      maxFaces: maxFaces,
      visibleMaterial: visibleMaterial,
      visibleObject: visibleObject,
      hiddenObjects: hiddenObjects,
      panX: panX,
      panY: panY,
    ),
  );
}

/// The [budget] triangles nearest the camera, without sorting the rest.
///
/// A histogram over the perspective divide, which is monotonic in depth: count
/// how many triangles fall in each of [_depthBuckets] bands, walk the bands
/// from nearest until the budget is used up, and take everything above that
/// band. Three linear passes instead of an n-log-n sort, and it never
/// allocates a boxed list.
///
/// The cut is approximate at the boundary band -- triangles there are taken in
/// index order rather than by exact depth -- which does not matter: this only
/// runs when a model is too big to draw honestly anyway, and the overlay says
/// so.
Int32List _nearestTriangles(
  RasterScene scene,
  Float32List invW,
  int triangleCount,
  int budget,
) {
  final nearest = Float32List(triangleCount);
  var low = double.infinity;
  var high = double.negativeInfinity;
  for (var i = 0; i < triangleCount; i += 1) {
    final a = scene.triangleIndices[i * 3];
    final b = scene.triangleIndices[i * 3 + 1];
    final c = scene.triangleIndices[i * 3 + 2];
    final value = math.max(invW[a], math.max(invW[b], invW[c]));
    nearest[i] = value;
    if (value < low) low = value;
    if (value > high) high = value;
  }

  final span = high - low;
  if (!(span > 0)) {
    // Every triangle at one depth: nothing to choose between, take the first.
    final flat = Int32List(budget);
    for (var i = 0; i < budget; i += 1) {
      flat[i] = i;
    }
    return flat;
  }

  final counts = Int32List(_depthBuckets);
  final bucketOf = Int32List(triangleCount);
  for (var i = 0; i < triangleCount; i += 1) {
    // Bucket 0 is the nearest, so the scan below walks forward.
    var bucket = (((high - nearest[i]) / span) * (_depthBuckets - 1)).floor();
    if (bucket < 0) bucket = 0;
    if (bucket >= _depthBuckets) bucket = _depthBuckets - 1;
    bucketOf[i] = bucket;
    counts[bucket] += 1;
  }

  var cutoff = _depthBuckets - 1;
  var running = 0;
  for (var bucket = 0; bucket < _depthBuckets; bucket += 1) {
    running += counts[bucket];
    if (running >= budget) {
      cutoff = bucket;
      break;
    }
  }

  final picked = Int32List(budget);
  var written = 0;
  for (var i = 0; i < triangleCount && written < budget; i += 1) {
    if (bucketOf[i] <= cutoff) picked[written++] = i;
  }
  return written == budget ? picked : Int32List.sublistView(picked, 0, written);
}

/// Everything one frame needs, in a single sendable object.
class RasterRequest {
  const RasterRequest({
    required this.scene,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.width,
    required this.height,
    required this.renderMode,
    required this.lightingMode,
    required this.cullBackFaces,
    this.useBaseTexture = true,
    this.useNormalMaps = true,
    this.useEmissiveMaps = true,
    this.useSpecular = true,
    this.backgroundArgb = 0xffe9edf3,
    this.maxFaces = maxRenderedFaces,
    this.visibleMaterial = -1,
    this.visibleObject = -1,
    this.hiddenObjects,
    this.panX = 0,
    this.panY = 0,
  });

  final RasterScene scene;
  final double yaw;
  final double pitch;
  final double zoom;
  final int width;
  final int height;
  final RenderMode renderMode;
  final LightingMode lightingMode;
  final bool cullBackFaces;

  /// The shading channels, each switchable on its own.
  ///
  /// Turning one off is how you find out what it was contributing: a model
  /// that looks wrong with normal maps on and right with them off has a bad
  /// tangent frame, not a bad texture.
  final bool useBaseTexture;
  final bool useNormalMaps;
  final bool useEmissiveMaps;
  final bool useSpecular;
  final int backgroundArgb;
  final int maxFaces;

  /// Draw only the triangles using this material, or every one when negative.
  ///
  /// Some packs stack every variant of a character in one file, sharing the
  /// geometry and differing only by material -- `SimplePeople3.fbx` has 12 of
  /// them in the same place. Drawn together they fight for the same pixels at
  /// exactly the same depth, which no depth buffer can settle. Drawn one at a
  /// time they are twelve characters.
  final int visibleMaterial;

  /// Restrict drawing to one node of the file; negative draws all of them.
  ///
  /// The other way to take a character sheet apart, and the one that works
  /// when the material split does not follow the characters: Ancient Empire's
  /// sheet puts all eleven bodies in one material, and the nodes are the only
  /// seam left.
  final int visibleObject;

  /// Nodes not to draw, one byte per node, non-zero meaning hidden.
  ///
  /// How a modular kit is drawn as one model: a mech ships eight heads and ten
  /// shoulder plates in the same file, all at the same joints, and this is the
  /// mask that leaves one of each. Null draws everything.
  ///
  /// A mask rather than a set because the frame goes to a worker isolate, and
  /// typed bytes cross that boundary without being rebuilt.
  final Uint8List? hiddenObjects;

  /// Where the model's origin sits on screen, as a fraction of the shorter
  /// side from the centre. Zero is centred; positive x is right, positive y
  /// is up. A fraction rather than pixels so the same camera frames the same
  /// view at any size.
  final double panX;
  final double panY;

  /// The same frame, to be drawn from another copy of the same scene.
  ///
  /// [RenderWorker] sends the frame with [RasterScene.placeholder] in place of
  /// the real scene and the worker puts its own held copy back, because an
  /// isolate message is a deep copy: sending the scene with every frame would
  /// copy the whole flattened model -- megabytes on a large one -- for each
  /// frame of a drag.
  RasterRequest withScene(RasterScene replacement) => RasterRequest(
    scene: replacement,
    yaw: yaw,
    pitch: pitch,
    zoom: zoom,
    width: width,
    height: height,
    renderMode: renderMode,
    lightingMode: lightingMode,
    cullBackFaces: cullBackFaces,
    useBaseTexture: useBaseTexture,
    useNormalMaps: useNormalMaps,
    useEmissiveMaps: useEmissiveMaps,
    useSpecular: useSpecular,
    backgroundArgb: backgroundArgb,
    maxFaces: maxFaces,
    visibleMaterial: visibleMaterial,
    visibleObject: visibleObject,
    hiddenObjects: hiddenObjects,
    panX: panX,
    panY: panY,
  );
}

/// Renders a frame. Pure, and free of `dart:ui`, so it runs equally well on a
/// worker isolate; see [rasterizeSceneInIsolate].
RasterResult rasterizeScene(RasterRequest request) {
  countUiStage('raster');
  final scene = request.scene;
  final width = request.width;
  final height = request.height;
  final pixels = Uint8List(width * height * 4);
  final depth = Float32List(width * height);

  final bgR = (request.backgroundArgb >> 16) & 0xff;
  final bgG = (request.backgroundArgb >> 8) & 0xff;
  final bgB = request.backgroundArgb & 0xff;
  final bgA = (request.backgroundArgb >> 24) & 0xff;
  // A word at a time rather than a byte at a time. [pixels] is RGBA in memory
  // order, so on a little-endian host the first byte is the low byte of the
  // word; every platform this app builds for is little-endian, and the
  // fallback below keeps the picture right if that ever stops being true.
  if (Endian.host == Endian.little) {
    Uint32List.view(pixels.buffer).fillRange(
      0,
      width * height,
      (bgA << 24) | (bgB << 16) | (bgG << 8) | bgR,
    );
  } else {
    for (var i = 0; i < pixels.length; i += 4) {
      pixels[i] = bgR;
      pixels[i + 1] = bgG;
      pixels[i + 2] = bgB;
      pixels[i + 3] = bgA;
    }
  }
  // Larger is nearer, so the buffer starts at "infinitely far".
  depth.fillRange(0, depth.length, -double.infinity);

  final vertexCount = scene.positions.length ~/ 3;
  final screenX = Float32List(vertexCount);
  final screenY = Float32List(vertexCount);
  final invW = Float32List(vertexCount);
  final viewX = Float32List(vertexCount);
  final viewY = Float32List(vertexCount);
  final viewZ = Float32List(vertexCount);

  final shorter = math.min(width, height);
  final centerX = width / 2 + request.panX * shorter;
  final centerY = height / 2 - request.panY * shorter;
  final scale = shorter * .38 * request.zoom;
  final sy = math.sin(request.yaw);
  final cy = math.cos(request.yaw);
  final sx = math.sin(request.pitch);
  final cx = math.cos(request.pitch);

  for (var i = 0; i < vertexCount; i += 1) {
    final vx = scene.positions[i * 3];
    final vy = scene.positions[i * 3 + 1];
    final vz = scene.positions[i * 3 + 2];
    final x1 = vx * cy + vz * sy;
    final z1 = -vx * sy + vz * cy;
    final y1 = vy * cx - z1 * sx;
    final z2 = vy * sx + z1 * cx;
    final perspective = 2.8 / (2.8 + z2);
    viewX[i] = x1;
    viewY[i] = y1;
    viewZ[i] = z2;
    invW[i] = perspective;
    screenX[i] = centerX + x1 * scale * perspective;
    screenY[i] = centerY - y1 * scale * perspective;
  }

  final triangleCount = scene.totalTriangles;
  // Null means "every triangle, in order", which is the overwhelmingly common
  // case. Building a List<int> of every index cost more than the drawing did
  // on a large model: 261,410 boxed integers allocated per frame, and then a
  // comparison sort over them that made the *capped* render slower than the
  // uncapped one -- 576ms against 233ms.
  Int32List? order;
  if (request.maxFaces >= 0 && triangleCount > request.maxFaces) {
    order = _nearestTriangles(scene, invW, triangleCount, request.maxFaces);
  }

  final (lx, ly, lz) = request.lightingMode == LightingMode.top
      ? (0.0, 1.0, 0.0)
      : (-0.45, 0.75, -0.5);
  final lightDirection = Vec3(lx, ly, lz);
  final textured = request.renderMode == RenderMode.textured;

  var drawn = 0;
  final hiddenObjects = request.hiddenObjects;
  final drawCount = order?.length ?? triangleCount;
  for (var orderIndex = 0; orderIndex < drawCount; orderIndex += 1) {
    final triangleIndex = order == null ? orderIndex : order[orderIndex];
    final i0 = scene.triangleIndices[triangleIndex * 3];
    final i1 = scene.triangleIndices[triangleIndex * 3 + 1];
    final i2 = scene.triangleIndices[triangleIndex * 3 + 2];

    final x0 = screenX[i0], y0 = screenY[i0];
    final x1 = screenX[i1], y1 = screenY[i1];
    final x2 = screenX[i2], y2 = screenY[i2];

    final area = (x1 - x0) * (y2 - y0) - (x2 - x0) * (y1 - y0);
    if (area == 0) continue;
    if (request.cullBackFaces && area < 0) continue;

    final materialIndex = scene.triangleMaterial[triangleIndex];
    if (request.visibleMaterial >= 0 &&
        materialIndex != request.visibleMaterial) {
      continue;
    }
    if (request.visibleObject >= 0 &&
        scene.triangleObject[triangleIndex] != request.visibleObject) {
      continue;
    }
    if (hiddenObjects != null) {
      final object = scene.triangleObject[triangleIndex];
      if (object >= 0 &&
          object < hiddenObjects.length &&
          hiddenObjects[object] != 0) {
        continue;
      }
    }
    drawn += 1;

    final material =
        (materialIndex >= 0 && materialIndex < scene.materials.length)
        ? scene.materials[materialIndex]
        : null;
    final hasUvs = scene.triangleHasUv[triangleIndex] == 1;
    final uvBase = triangleIndex * 6;
    final uvs = hasUvs
        ? <Vec2>[
            Vec2(scene.triangleUvs[uvBase], scene.triangleUvs[uvBase + 1]),
            Vec2(scene.triangleUvs[uvBase + 2], scene.triangleUvs[uvBase + 3]),
            Vec2(scene.triangleUvs[uvBase + 4], scene.triangleUvs[uvBase + 5]),
          ]
        : const <Vec2>[];

    final geometricNormal = _rasterFaceNormal(viewX, viewY, viewZ, i0, i1, i2);
    final viewTriangle = [
      Vec3(viewX[i0], viewY[i0], viewZ[i0]),
      Vec3(viewX[i1], viewY[i1], viewZ[i1]),
      Vec3(viewX[i2], viewY[i2], viewZ[i2]),
    ];
    final faceLight = request.lightingMode == LightingMode.unlit
        ? 1.0
        : faceDiffuseWithNormalMap(
            geometricNormal: geometricNormal,
            lightDirection: lightDirection,
            viewPositions: viewTriangle,
            uvs: uvs,
          );

    final perPixelNormals =
        request.useNormalMaps &&
        request.lightingMode != LightingMode.unlit &&
        hasUvs &&
        material != null &&
        material.hasNormalMap &&
        !isDegenerateUvTriangle(uvs);

    final baseArgb = material == null
        ? 0xb4b4b4
        : (textured ? material.baseArgbTextured : material.baseArgbFlat);
    final opacity = material?.opacity ?? 1.0;
    final packedTint = scene.triangleTint[triangleIndex];

    var minX = math.min(x0, math.min(x1, x2)).floor();
    var maxX = math.max(x0, math.max(x1, x2)).ceil();
    var minY = math.min(y0, math.min(y1, y2)).floor();
    var maxY = math.max(y0, math.max(y1, y2)).ceil();
    if (minX < 0) minX = 0;
    if (minY < 0) minY = 0;
    if (maxX > width - 1) maxX = width - 1;
    if (maxY > height - 1) maxY = height - 1;
    if (minX > maxX || minY > maxY) continue;

    final invArea = 1.0 / area;
    final w0 = invW[i0], w1 = invW[i1], w2 = invW[i2];

    // Everything constant across the face, hoisted: doing this per pixel cost
    // more than the shading itself.
    final flatR = (baseArgb >> 16) & 0xff;
    final flatG = (baseArgb >> 8) & 0xff;
    final flatB = baseArgb & 0xff;
    final tinted = packedTint >= 0;
    final tintRFixed = tinted ? ((packedTint >> 16) & 0xff) : 256;
    final tintGFixed = tinted ? ((packedTint >> 8) & 0xff) : 256;
    final tintBFixed = tinted ? (packedTint & 0xff) : 256;
    final opaque = opacity >= 0.999;
    final inverseOpacity = 1 - opacity;
    final lightFixed = (faceLight * 256).toInt();

    // Blinn-Phong specular. The view direction is fixed (the camera looks
    // down +z), so the half vector is constant per face and only the normal
    // varies -- cheap enough to afford per pixel when a normal map is active.
    final specularStrength =
        textured &&
            request.useSpecular &&
            request.lightingMode != LightingMode.unlit
        ? (material?.specularFactor ?? 0).clamp(0.0, 1.0)
        : 0.0;
    final shininess = material == null
        ? 8.0
        : 4 + (1 - material.roughness.clamp(0.0, 1.0)) * 120;
    final emissivePixels = textured && request.useEmissiveMaps
        ? material?.emissivePixels
        : null;
    final emissiveFactor = material?.emissiveFactor ?? 0;
    final emissiveWidth = material?.emissiveWidth ?? 0;
    // Exporters routinely leave the factor at 0 while still assigning an
    // emissive texture. Honouring that literally would hide every emissive map
    // in the library, so a map with no factor renders at full strength.
    final emissiveScale = emissiveFactor <= 0
        ? 1.0
        : emissiveFactor.clamp(0.0, 4.0);

    final texPixels = textured && request.useBaseTexture && hasUvs
        ? material?.texturePixels
        : null;
    final texWidth = material?.textureWidth ?? 0;
    final texMaxX = texWidth - 1;
    final texMaxY = (material?.textureHeight ?? 0) - 1;

    final u0w = hasUvs ? uvs[0].x * w0 : 0.0;
    final v0w = hasUvs ? uvs[0].y * w0 : 0.0;
    final u1w = hasUvs ? uvs[1].x * w1 : 0.0;
    final v1w = hasUvs ? uvs[1].y * w1 : 0.0;
    final u2w = hasUvs ? uvs[2].x * w2 : 0.0;
    final v2w = hasUvs ? uvs[2].y * w2 : 0.0;

    // Barycentric weights are affine in screen space, so step them rather than
    // recomputing two edge functions per pixel.
    final b0dx = (y1 - y2) * invArea;
    final b1dx = (y2 - y0) * invArea;
    final b0dy = (x2 - x1) * invArea;
    final b1dy = (x0 - x2) * invArea;

    final startX = minX + 0.5;
    final startY = minY + 0.5;
    var rowB0 =
        ((x1 - startX) * (y2 - startY) - (x2 - startX) * (y1 - startY)) *
        invArea;
    var rowB1 =
        ((x2 - startX) * (y0 - startY) - (x0 - startX) * (y2 - startY)) *
        invArea;

    for (var py = minY; py <= maxY; py += 1) {
      var b0 = rowB0;
      var b1 = rowB1;
      var offset = py * width + minX;
      for (var px = minX; px <= maxX; px += 1, offset += 1) {
        final b2 = 1.0 - b0 - b1;
        if (b0 >= 0 && b1 >= 0 && b2 >= 0) {
          final pixelInvW = b0 * w0 + b1 * w1 + b2 * w2;
          if (pixelInvW > depth[offset]) {
            int r = flatR, g = flatG, b = flatB;
            double u = 0, v = 0;
            if (texPixels != null || perPixelNormals) {
              u = (b0 * u0w + b1 * u1w + b2 * u2w) / pixelInvW;
              v = (b0 * v0w + b1 * v1w + b2 * v2w) / pixelInvW;
            }
            if (texPixels != null) {
              var fu = u - u.floorToDouble();
              var fv = v - v.floorToDouble();
              if (fu < 0) fu += 1;
              if (fv < 0) fv += 1;
              final texelIndex =
                  (((fv * texMaxY).toInt() * texWidth) +
                      (fu * texMaxX).toInt()) *
                  4;
              if (texelIndex >= 0 && texelIndex + 2 < texPixels.length) {
                r = texPixels[texelIndex];
                g = texPixels[texelIndex + 1];
                b = texPixels[texelIndex + 2];
              }
            }
            if (tinted) {
              r = (r * tintRFixed) >> 8;
              g = (g * tintGFixed) >> 8;
              b = (b * tintBFixed) >> 8;
            }

            var shade = lightFixed;
            Vec3? pixelNormal;
            if (perPixelNormals) {
              final sampled = material.sampleNormal(u, v);
              if (sampled != null) {
                pixelNormal = sampled;
                shade =
                    (faceDiffuseWithNormalMap(
                              geometricNormal: geometricNormal,
                              lightDirection: lightDirection,
                              viewPositions: viewTriangle,
                              uvs: uvs,
                              sampledNormal: sampled,
                            ) *
                            256)
                        .toInt();
              }
            }

            r = (r * shade) >> 8;
            g = (g * shade) >> 8;
            b = (b * shade) >> 8;

            if (specularStrength > 0) {
              final highlight = _specularTerm(
                normal: pixelNormal ?? geometricNormal,
                lightDirection: lightDirection,
                shininess: shininess,
              );
              if (highlight > 0) {
                final add = (highlight * specularStrength * 255).toInt();
                r += add;
                g += add;
                b += add;
              }
            }

            if (emissivePixels != null && emissiveWidth > 0) {
              final emissive = material!.sampleEmissive(u, v);
              if (emissive != null) {
                // Additive: an emissive surface is lit by itself, so it does
                // not go dark when the geometric light misses it.
                r += (((emissive >> 16) & 0xff) * emissiveScale).toInt();
                g += (((emissive >> 8) & 0xff) * emissiveScale).toInt();
                b += ((emissive & 0xff) * emissiveScale).toInt();
              }
            }

            if (r > 255) r = 255;
            if (g > 255) g = 255;
            if (b > 255) b = 255;

            final target = offset * 4;
            if (opaque) {
              pixels[target] = r;
              pixels[target + 1] = g;
              pixels[target + 2] = b;
              pixels[target + 3] = 255;
            } else {
              // Translucent faces blend against whatever is already there.
              // Without sorting that is approximate: the price of correct
              // opaque depth.
              pixels[target] = (r * opacity + pixels[target] * inverseOpacity)
                  .toInt();
              pixels[target + 1] =
                  (g * opacity + pixels[target + 1] * inverseOpacity).toInt();
              pixels[target + 2] =
                  (b * opacity + pixels[target + 2] * inverseOpacity).toInt();
              pixels[target + 3] = 255;
            }
            depth[offset] = pixelInvW;
          }
        }
        b0 += b0dx;
        b1 += b1dx;
      }
      rowB0 += b0dy;
      rowB1 += b1dy;
    }
  }

  return RasterResult(
    pixels: pixels,
    width: width,
    height: height,
    drawnFaces: drawn,
    totalFaces: triangleCount,
  );
}

/// Renders a frame on a worker isolate, so a full-resolution frame does not
/// stall the window.
///
/// Spawns an isolate per call, which is why the viewer does not use this for
/// the frames of a drag -- see [RenderWorker].
Future<RasterResult> rasterizeSceneInIsolate(RasterRequest request) {
  return Isolate.run(() => rasterizeScene(request));
}

/// A name for a mesh's flattened scene, unique for as long as the mesh lives.
///
/// [RenderWorker] holds its scenes under this name, so a name that can repeat
/// would draw the wrong model: `identityHashCode` is not unique -- it may be
/// handed out again for a different object once the first is collected. An
/// [Expando] hangs the name on the mesh itself, so it is unique while the mesh
/// exists and collected along with it.
final Expando<String> _sceneNames = Expando<String>('raster scene name');
var _sceneNameCount = 0;

/// The name of the scene flattened from [mesh] under [uvSetOverride].
///
/// The UV set is part of the name because it changes the flattened scene --
/// [RasterScene.fromMesh] bakes the chosen UVs in -- while leaving the mesh
/// the same object.
String sceneNameFor(MeshModel mesh, String? uvSetOverride) {
  final name = _sceneNames[mesh] ??= 'mesh${_sceneNameCount += 1}';
  return '$name|${uvSetOverride ?? ''}';
}

/// One frame asked of the render worker.
///
/// [scene] is null in the ordinary case: the worker holds the scene under
/// [sceneKey] from an earlier frame, and [request] carries
/// [RasterScene.placeholder] in its place. The worker asks for it when it does
/// not have it.
class RenderFrameMessage {
  const RenderFrameMessage({
    required this.id,
    required this.sceneKey,
    required this.request,
    this.scene,
  });

  final int id;
  final String sceneKey;
  final RasterRequest request;
  final RasterScene? scene;
}

/// A rendered frame, a request for the scene, or a failure.
///
/// The frame travels as a plain [RasterResult], which copies its pixel buffer
/// across. [TransferableTypedData] would move it instead, and was tried: the
/// round trip for a frame with nothing in it to draw measured 4.4 ms either
/// way, against 0.2 ms for the same trip at 1x1, so the cost that scales with
/// the buffer is allocating and reclaiming it, not copying it. Keeping the
/// plain result avoids a class whose bytes may be read only once.
class RenderFrameReply {
  const RenderFrameReply.frame(this.id, RasterResult this.result)
    : needsScene = false,
      error = null;
  const RenderFrameReply.needsScene(this.id)
    : result = null,
      needsScene = true,
      error = null;
  const RenderFrameReply.failed(this.id, String this.error)
    : result = null,
      needsScene = false;

  final int id;
  final RasterResult? result;

  /// The worker does not hold the scene this frame named; send it and retry.
  final bool needsScene;
  final String? error;
}

/// How many flattened scenes the worker keeps.
///
/// One would be enough for the viewer alone, but a variant grid draws the same
/// mesh in many cells and the animation preview sits beside the still view, so
/// a single slot would have two views evicting each other's scene every frame
/// and paying the transfer again each time. Three covers the cases that exist
/// and bounds what the worker holds.
const renderWorkerSceneSlots = 3;

/// Worker entry point. Top-level by necessity: isolates are spawned by
/// function reference, and a closure here would capture its surroundings.
Future<void> renderWorkerEntry(SendPort host) async {
  final port = ReceivePort();
  host.send(port.sendPort);

  // Insertion-ordered, so the oldest key is the first one -- this is the
  // eviction order.
  final held = <String, RasterScene>{};

  await for (final message in port) {
    if (message is! RenderFrameMessage) break;

    final offered = message.scene;
    if (offered != null) {
      held.remove(message.sceneKey);
      held[message.sceneKey] = offered;
      while (held.length > renderWorkerSceneSlots) {
        held.remove(held.keys.first);
      }
    }

    final scene = held[message.sceneKey];
    if (scene == null) {
      host.send(RenderFrameReply.needsScene(message.id));
      continue;
    }

    try {
      host.send(
        RenderFrameReply.frame(
          message.id,
          rasterizeScene(message.request.withScene(scene)),
        ),
      );
    } catch (error) {
      host.send(RenderFrameReply.failed(message.id, error.toString()));
    }
  }
  port.close();
}

/// The rasteriser on an isolate that stays alive between frames.
///
/// The viewer used to draw moving frames by calling [rasterizeScene] straight
/// on the UI isolate, because the alternative on offer was
/// [rasterizeSceneInIsolate], which spawns an isolate per call. So every frame
/// of a drag was time the window could not lay out, paint, or read the mouse.
/// Measured at half resolution in a 900x700 panel, steady state: 8 ms a frame
/// for an ordinary kit model, and 36-47 ms for the 33k- and 133k-face meshes
/// in this library -- 21 frames a second before the rest of the frame is
/// counted, which is what "not real time" was.
///
/// This keeps one isolate and one set of flattened scenes, so a frame costs a
/// message with a camera in it. The UI isolate is then free while the frame is
/// drawn, and the raster cost stops being added to the cost of the rebuild.
class RenderWorker {
  RenderWorker._();

  static RenderWorker? _shared;

  /// The process-wide worker. Views share it deliberately: frames then queue
  /// behind each other instead of competing for cores with the UI isolate.
  static RenderWorker get shared => _shared ??= RenderWorker._();

  Isolate? _isolate;
  SendPort? _send;
  ReceivePort? _receive;
  Future<void>? _starting;

  var _nextId = 0;
  final Map<int, _PendingFrame> _pending = {};

  /// How many times a flattened scene has been sent across to the worker.
  ///
  /// The whole point of a worker that stays alive is that this counts scenes
  /// and not frames, so a drag of a hundred frames sends one. Read by the
  /// tests; nothing in the app depends on it.
  var sceneTransfers = 0;

  /// True once the worker is up. Tests use it to tell "fell back to this
  /// isolate" from "rendered elsewhere".
  bool get running => _send != null;

  Future<void> _start() async {
    final receive = ReceivePort();
    _receive = receive;
    final ready = Completer<SendPort>();

    receive.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is RenderFrameReply) {
        _settle(message);
        return;
      }
      // A null is the exit notification: the worker died, so nothing in
      // flight will ever be answered.
      if (message == null) _failAll('the render worker stopped');
    });

    _isolate = await Isolate.spawn(
      renderWorkerEntry,
      receive.sendPort,
      onExit: receive.sendPort,
      errorsAreFatal: true,
      debugName: 'raster',
    );
    _send = await ready.future;
  }

  void _settle(RenderFrameReply reply) {
    final pending = _pending[reply.id];
    if (pending == null) return;

    if (reply.needsScene) {
      // First frame for this scene, or the worker has since evicted it.
      sceneTransfers += 1;
      _send?.send(
        RenderFrameMessage(
          id: pending.id,
          sceneKey: pending.sceneKey,
          request: pending.request.withScene(RasterScene.placeholder),
          scene: pending.scene,
        ),
      );
      return;
    }

    _pending.remove(reply.id);
    final result = reply.result;
    if (result != null) {
      pending.completer.complete(result);
    } else {
      pending.completer.completeError(
        StateError(reply.error ?? 'the render worker failed'),
      );
    }
  }

  void _failAll(String reason) {
    _send = null;
    _isolate = null;
    _starting = null;
    _receive?.close();
    _receive = null;
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final pending in waiting) {
      pending.completer.completeError(StateError(reason));
    }
  }

  /// Renders [request]'s frame, keeping its scene on the worker under
  /// [sceneKey] so later frames for the same scene need not carry it.
  ///
  /// Falls back to drawing on this isolate if the worker cannot be started:
  /// a viewer that draws while stalling the window is better than one that
  /// shows nothing.
  Future<RasterResult> render(
    RasterRequest request, {
    required String sceneKey,
  }) async {
    try {
      await (_starting ??= _start());
    } catch (error) {
      _failAll('the render worker could not start: $error');
      return rasterizeScene(request);
    }

    final send = _send;
    if (send == null) return rasterizeScene(request);

    final id = _nextId += 1;
    final pending = _PendingFrame(
      id: id,
      sceneKey: sceneKey,
      request: request,
      scene: request.scene,
    );
    _pending[id] = pending;

    // The scene is left out on purpose; the worker asks when it needs it.
    send.send(
      RenderFrameMessage(
        id: id,
        sceneKey: sceneKey,
        request: request.withScene(RasterScene.placeholder),
      ),
    );
    return pending.completer.future;
  }

  /// Stops the worker. The app never needs this -- the isolate costs nothing
  /// idle and lives as long as the window -- but a test that leaves it running
  /// never finishes.
  void dispose() {
    _isolate?.kill(priority: Isolate.immediate);
    _failAll('the render worker was disposed');
    if (identical(_shared, this)) _shared = null;
  }
}

class _PendingFrame {
  _PendingFrame({
    required this.id,
    required this.sceneKey,
    required this.request,
    required this.scene,
  });

  final int id;
  final String sceneKey;

  /// Kept whole, scene included, so the frame can be sent again with the
  /// scene attached when the worker says it does not hold it.
  final RasterRequest request;
  final RasterScene scene;
  final completer = Completer<RasterResult>();
}

/// Blinn-Phong highlight for a normal under a light.
///
/// The camera looks down +z here, so the view direction is constant and the
/// half vector needs no per-pixel camera maths.
double _specularTerm({
  required Vec3 normal,
  required Vec3 lightDirection,
  required double shininess,
}) {
  final lightLength = math.sqrt(
    lightDirection.x * lightDirection.x +
        lightDirection.y * lightDirection.y +
        lightDirection.z * lightDirection.z,
  );
  final normalLength = math.sqrt(
    normal.x * normal.x + normal.y * normal.y + normal.z * normal.z,
  );
  if (lightLength < 1e-9 || normalLength < 1e-9) return 0;

  // View direction towards the camera, plus the light, normalised.
  final hx = lightDirection.x / lightLength;
  final hy = lightDirection.y / lightLength;
  final hz = lightDirection.z / lightLength - 1;
  final halfLength = math.sqrt(hx * hx + hy * hy + hz * hz);
  if (halfLength < 1e-9) return 0;

  final cosine =
      ((normal.x * hx + normal.y * hy + normal.z * hz) /
              (normalLength * halfLength))
          .abs();
  return math.pow(cosine, shininess).toDouble();
}

Vec3 _rasterFaceNormal(
  Float32List viewX,
  Float32List viewY,
  Float32List viewZ,
  int i0,
  int i1,
  int i2,
) {
  final ux = viewX[i1] - viewX[i0];
  final uy = viewY[i1] - viewY[i0];
  final uz = viewZ[i1] - viewZ[i0];
  final vx = viewX[i2] - viewX[i0];
  final vy = viewY[i2] - viewY[i0];
  final vz = viewZ[i2] - viewZ[i0];
  return Vec3(uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx);
}

class MeshPainter extends CustomPainter {
  MeshPainter({
    required this.mesh,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.renderMode,
    required this.lightingMode,
    required this.cullBackFaces,
    this.panX = 0,
    this.panY = 0,
    this.useNormalMaps = true,
    this.uvSetOverride,
    this.hiddenObjects,
  });

  final MeshModel mesh;
  final double yaw;
  final double pitch;
  final double zoom;
  final RenderMode renderMode;
  final LightingMode lightingMode;
  final String? uvSetOverride;
  final bool cullBackFaces;
  final bool useNormalMaps;
  final double panX;
  final double panY;

  /// See [RasterRequest.hiddenObjects]. Wireframe honours a kit's slots too:
  /// the point of looking at a wireframe is to see the shape you picked.
  final Uint8List? hiddenObjects;

  @override
  void paint(Canvas canvas, Size size) {
    final shorter = math.min(size.width, size.height);
    final center = Offset(
      size.width / 2 + panX * shorter,
      size.height / 2 - panY * shorter,
    );
    final scale = shorter * .38 * zoom;
    final sy = math.sin(yaw);
    final cy = math.cos(yaw);
    final sx = math.sin(pitch);
    final cx = math.cos(pitch);
    final projected = <_Projected>[];
    final viewVertices = <Vec3>[];

    for (final vertex in mesh.vertices) {
      final x1 = vertex.x * cy + vertex.z * sy;
      final z1 = -vertex.x * sy + vertex.z * cy;
      final y1 = vertex.y * cx - z1 * sx;
      final z2 = vertex.y * sx + z1 * cx;
      final perspective = 2.8 / (2.8 + z2);
      viewVertices.add(Vec3(x1, y1, z2));
      projected.add(
        _Projected(
          center.dx + x1 * scale * perspective,
          center.dy - y1 * scale * perspective,
          z2,
        ),
      );
    }

    final facePaint = Paint()..style = PaintingStyle.fill;

    // Flat palette faces are the bulk of this kind of content, and they all
    // draw the same way: one triangle, one colour. Collect runs of them and
    // issue a single drawVertices instead of a path per face. The batch is
    // flushed whenever a differently-drawn face comes up, so the painter's
    // back-to-front order still holds.
    final batchPositions = <double>[];
    final batchColors = <int>[];
    final batchPaint = Paint()
      ..style = PaintingStyle.fill
      // Interior edges of a shared mesh line up exactly; antialiasing them
      // leaves visible seams between triangles.
      ..isAntiAlias = false;

    void flushFlatBatch() {
      if (batchPositions.isEmpty) return;
      final vertices = ui.Vertices.raw(
        ui.VertexMode.triangles,
        Float32List.fromList(batchPositions),
        colors: Int32List.fromList(batchColors),
      );
      canvas.drawVertices(vertices, BlendMode.dst, batchPaint);
      batchPositions.clear();
      batchColors.clear();
    }

    final edgePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0xff18324a).withValues(alpha: .62);
    final drawEdges =
        renderMode == RenderMode.wireframe || renderMode == RenderMode.solid;

    // Depth once per face, not once per comparison: the old comparator
    // recomputed both sides on every compare.
    final faces = mesh.faces;
    final depths = List<double>.filled(faces.length, 0);
    final visible = List<bool>.filled(faces.length, false);
    for (var index = 0; index < faces.length; index += 1) {
      final face = faces[index];
      if (face.indices.any((i) => i < 0 || i >= projected.length)) continue;
      final mask = hiddenObjects;
      if (mask != null) {
        final object = face.objectIndex;
        if (object >= 0 && object < mask.length && mask[object] != 0) continue;
      }
      depths[index] = _faceDepth(projected, face);
      if (cullBackFaces && face.indices.length >= 3) {
        final p0 = projected[face.indices[0]];
        final p1 = projected[face.indices[1]];
        final p2 = projected[face.indices[2]];
        if (isBackFacingTriangle(p0.x, p0.y, p1.x, p1.y, p2.x, p2.y)) {
          continue;
        }
      }
      visible[index] = true;
    }

    final order = selectRenderedFaceOrder(
      depths: depths,
      visible: visible,
      budget: maxRenderedFaces,
    );

    for (final faceIndex in order) {
      final face = faces[faceIndex];
      final material =
          (face.materialIndex >= 0 &&
              face.materialIndex < mesh.materials.length)
          ? mesh.materials[face.materialIndex]
          : null;
      final textureUvs = face.uvsFor(uvSetOverride ?? material?.uvSet);
      final light = _faceLight(
        viewVertices,
        face,
        lightingMode,
        material: material,
        uvs: textureUvs,
        useNormalMap: useNormalMaps,
      );
      // Synty-style palette models map an entire face to one texel, which
      // makes the UV triangle degenerate. The textured path bails out on that
      // (its inverse transform does not exist), so those faces used to render
      // as the bare base colour -- half of every model, unpainted. Sample the
      // texel and fill instead: same result, far cheaper.
      final flatTexel =
          renderMode == RenderMode.textured &&
              material != null &&
              textureUvs.length == 3 &&
              isDegenerateUvTriangle(textureUvs)
          // If the readback failed, the average texture colour still beats
          // showing the untextured base.
          ? (material.sampleTexture(textureUvs[0]) ?? material.textureColor)
          : null;

      if (flatTexel != null) {
        var faceColor = flatTexel;
        final vertexTint = mesh.averageFaceVertexColor(face);
        if (vertexTint != null) {
          faceColor = _multiplyColor(faceColor, vertexTint);
        }
        faceColor = _shadeColor(faceColor, light);
        final shaded = faceColor.withValues(
          alpha: mesh.opacityForMaterial(face.materialIndex),
        );

        if (face.indices.length == 3 && !drawEdges) {
          final p0 = projected[face.indices[0]];
          final p1 = projected[face.indices[1]];
          final p2 = projected[face.indices[2]];
          batchPositions.addAll([p0.x, p0.y, p1.x, p1.y, p2.x, p2.y]);
          final argb = shaded.toARGB32();
          batchColors.addAll([argb, argb, argb]);
          continue;
        }

        flushFlatBatch();
        final path = Path();
        final first = projected[face.indices.first];
        path.moveTo(first.x, first.y);
        for (final vertexIndex in face.indices.skip(1)) {
          final point = projected[vertexIndex];
          path.lineTo(point.x, point.y);
        }
        path.close();
        facePaint.color = shaded;
        canvas.drawPath(path, facePaint);
        if (drawEdges) canvas.drawPath(path, edgePaint);
        continue;
      }

      // Anything drawn another way has to wait for the batch to land first.
      flushFlatBatch();

      if (renderMode == RenderMode.textured &&
          material?.textureImage != null &&
          textureUvs.length == 3) {
        final p0 = projected[face.indices[0]];
        final p1 = projected[face.indices[1]];
        final p2 = projected[face.indices[2]];
        final vertexTint = mesh.averageFaceVertexColor(face);
        final texturedBase = Path()
          ..moveTo(p0.x, p0.y)
          ..lineTo(p1.x, p1.y)
          ..lineTo(p2.x, p2.y)
          ..close();

        // Lay down an opaque base first so transparent texels don't punch
        // through to the clear background.
        var baseColor = mesh.colorForMaterial(
          face.materialIndex,
          textured: false,
        );
        final materialOpacity = mesh.opacityForMaterial(face.materialIndex);
        if (vertexTint != null) {
          baseColor = _multiplyColor(baseColor, vertexTint);
        }
        facePaint.color = baseColor.withValues(alpha: materialOpacity);
        canvas.drawPath(texturedBase, facePaint);

        _drawTexturedTriangle(
          canvas,
          image: material!.textureImage!,
          a: Offset(p0.x, p0.y),
          b: Offset(p1.x, p1.y),
          c: Offset(p2.x, p2.y),
          uvA: textureUvs[0],
          uvB: textureUvs[1],
          uvC: textureUvs[2],
          alpha: materialOpacity,
        );
        if (vertexTint != null && !_isApproximatelyWhite(vertexTint)) {
          canvas.drawPath(
            texturedBase,
            Paint()
              ..color = vertexTint
              ..blendMode = BlendMode.modulate,
          );
        }
        if (light < 0.999) {
          canvas.drawPath(
            texturedBase,
            Paint()..color = Colors.black.withValues(alpha: (1 - light) * .7),
          );
        }
        if (drawEdges) {
          canvas.drawPath(
            Path()
              ..moveTo(p0.x, p0.y)
              ..lineTo(p1.x, p1.y)
              ..lineTo(p2.x, p2.y)
              ..close(),
            edgePaint,
          );
        }
        continue;
      }
      final path = Path();
      final first = projected[face.indices.first];
      path.moveTo(first.x, first.y);
      for (final vertexIndex in face.indices.skip(1)) {
        final point = projected[vertexIndex];
        path.lineTo(point.x, point.y);
      }
      path.close();
      if (renderMode != RenderMode.wireframe) {
        var faceColor = mesh.colorForMaterial(
          face.materialIndex,
          textured: renderMode == RenderMode.textured,
        );
        final materialOpacity = mesh.opacityForMaterial(face.materialIndex);
        final vertexTint = mesh.averageFaceVertexColor(face);
        if (vertexTint != null) {
          faceColor = _multiplyColor(faceColor, vertexTint);
        }
        faceColor = _shadeColor(faceColor, light);
        // Opaque unless the material itself asks for transparency. The old
        // blanket .92 in textured mode let interior geometry bleed through
        // solid walls, which reads as a broken asset.
        final fillAlpha = renderMode == RenderMode.solid
            ? 1.0
            : materialOpacity;
        facePaint.color = faceColor.withValues(alpha: fillAlpha);
        canvas.drawPath(path, facePaint);
      }
      if (drawEdges) {
        canvas.drawPath(path, edgePaint);
      }
    }
    flushFlatBatch();
  }

  static bool _isApproximatelyWhite(Color color) {
    final red = (color.r * 255).round().clamp(0, 255);
    final green = (color.g * 255).round().clamp(0, 255);
    final blue = (color.b * 255).round().clamp(0, 255);
    return red >= 250 && green >= 250 && blue >= 250;
  }

  static Color _multiplyColor(Color a, Color b) {
    final aAlpha = (a.a * 255).round().clamp(0, 255);
    final aRed = (a.r * 255).round().clamp(0, 255);
    final aGreen = (a.g * 255).round().clamp(0, 255);
    final aBlue = (a.b * 255).round().clamp(0, 255);
    final bAlpha = (b.a * 255).round().clamp(0, 255);
    final bRed = (b.r * 255).round().clamp(0, 255);
    final bGreen = (b.g * 255).round().clamp(0, 255);
    final bBlue = (b.b * 255).round().clamp(0, 255);
    final alpha = (aAlpha * bAlpha / 255).round();
    final red = (aRed * bRed / 255).round();
    final green = (aGreen * bGreen / 255).round();
    final blue = (aBlue * bBlue / 255).round();
    return Color.fromARGB(alpha, red, green, blue);
  }

  static Color _shadeColor(Color color, double light) {
    final factor = light.clamp(0.0, 1.0);
    return Color.fromARGB(
      (color.a * 255).round().clamp(0, 255),
      ((color.r * 255) * factor).round().clamp(0, 255),
      ((color.g * 255) * factor).round().clamp(0, 255),
      ((color.b * 255) * factor).round().clamp(0, 255),
    );
  }

  static double _faceLight(
    List<Vec3> vertices,
    MeshFace face,
    LightingMode mode, {
    MeshMaterial? material,
    List<Vec2> uvs = const [],
    bool useNormalMap = true,
  }) {
    if (mode == LightingMode.unlit || face.indices.length < 3) return 1;
    final a = vertices[face.indices[0]];
    final b = vertices[face.indices[1]];
    final c = vertices[face.indices[2]];
    final ux = b.x - a.x;
    final uy = b.y - a.y;
    final uz = b.z - a.z;
    final vx = c.x - a.x;
    final vy = c.y - a.y;
    final vz = c.z - a.z;
    final nx = uy * vz - uz * vy;
    final ny = uz * vx - ux * vz;
    final nz = ux * vy - uy * vx;
    final normalLength = math.sqrt(nx * nx + ny * ny + nz * nz);
    if (normalLength < 1e-9) return 1;

    final (lx, ly, lz) = mode == LightingMode.top
        ? (0.0, 1.0, 0.0)
        : (-0.45, 0.75, -0.5);

    final sampled = useNormalMap && material != null && material.hasNormalMap
        ? material.sampleNormal(
            Vec2(
              (uvs[0].x + uvs[1].x + uvs[2].x) / 3,
              (uvs[0].y + uvs[1].y + uvs[2].y) / 3,
            ),
          )
        : null;

    return faceDiffuseWithNormalMap(
      geometricNormal: Vec3(nx, ny, nz),
      lightDirection: Vec3(lx, ly, lz),
      viewPositions: [a, b, c],
      uvs: uvs,
      sampledNormal: uvs.length == 3 ? sampled : null,
    );
  }

  static void _drawTexturedTriangle(
    Canvas canvas, {
    required ui.Image image,
    required Offset a,
    required Offset b,
    required Offset c,
    required Vec2 uvA,
    required Vec2 uvB,
    required Vec2 uvC,
    double alpha = 1.0,
  }) {
    final w = image.width.toDouble();
    final h = image.height.toDouble();
    final s0 = Offset(uvA.x * w, uvA.y * h);
    final s1 = Offset(uvB.x * w, uvB.y * h);
    final s2 = Offset(uvC.x * w, uvC.y * h);

    final du1 = s1.dx - s0.dx;
    final dv1 = s1.dy - s0.dy;
    final du2 = s2.dx - s0.dx;
    final dv2 = s2.dy - s0.dy;
    final det = du1 * dv2 - dv1 * du2;
    if (det.abs() < 1e-6) return;

    final invDet = 1.0 / det;
    final dx1 = b.dx - a.dx;
    final dy1 = b.dy - a.dy;
    final dx2 = c.dx - a.dx;
    final dy2 = c.dy - a.dy;

    final m0 = (dx1 * dv2 - dx2 * dv1) * invDet;
    final m4 = (dx2 * du1 - dx1 * du2) * invDet;
    final m1 = (dy1 * dv2 - dy2 * dv1) * invDet;
    final m5 = (dy2 * du1 - dy1 * du2) * invDet;
    final m12 = a.dx - (m0 * s0.dx + m4 * s0.dy);
    final m13 = a.dy - (m1 * s0.dx + m5 * s0.dy);

    final clip = Path()
      ..moveTo(a.dx, a.dy)
      ..lineTo(b.dx, b.dy)
      ..lineTo(c.dx, c.dy)
      ..close();

    canvas.save();
    canvas.clipPath(clip);
    canvas.transform(
      Float64List.fromList([
        m0,
        m1,
        0,
        0,
        m4,
        m5,
        0,
        0,
        0,
        0,
        1,
        0,
        m12,
        m13,
        0,
        1,
      ]),
    );
    canvas.drawImage(
      image,
      Offset.zero,
      Paint()
        ..color = Color.fromARGB(
          (alpha.clamp(0.0, 1.0) * 255).round(),
          255,
          255,
          255,
        )
        ..blendMode = BlendMode.modulate,
    );
    canvas.restore();
  }

  static double _faceDepth(List<_Projected> projected, MeshFace face) {
    var depth = 0.0;
    for (final index in face.indices) {
      depth += projected[index].z;
    }
    return depth / face.indices.length;
  }

  @override
  bool shouldRepaint(covariant MeshPainter oldDelegate) {
    return oldDelegate.mesh != mesh ||
        oldDelegate.yaw != yaw ||
        oldDelegate.pitch != pitch ||
        oldDelegate.zoom != zoom ||
        oldDelegate.renderMode != renderMode ||
        oldDelegate.lightingMode != lightingMode ||
        oldDelegate.cullBackFaces != cullBackFaces ||
        oldDelegate.useNormalMaps != useNormalMaps ||
        oldDelegate.uvSetOverride != uvSetOverride ||
        hiddenObjectsDigest(oldDelegate.hiddenObjects) !=
            hiddenObjectsDigest(hiddenObjects);
  }
}

/// Upper bound on triangles drawn per frame. When a mesh exceeds it the
/// viewer draws the nearest [maxRenderedFaces] and says so in the overlay --
/// it must never quietly drop geometry in an inspection tool.
///
/// This was 14,000, which is a 2015 number. A 261,410-face mech rasterises
/// in 233ms at 640x640 -- fine for the settled frame, which runs on a worker
/// isolate -- while the cap drew 8,349 of its faces and showed a handful of
/// disconnected fragments floating in space. The cap is a safety valve for
/// something pathological, not a quality setting, so it sits well above any
/// real model.
const maxRenderedFaces = 400000;

/// Buckets used to pick the nearest faces without sorting them all.
const _depthBuckets = 1024;

/// Diffuse term for a face, optionally perturbed by a normal map.
///
/// Shading here is per face, not per pixel: this renderer draws a triangle at a
/// time, so a normal map can tilt a whole face but cannot add detail inside it.
/// Faces pinned to a single texel (the palette case) have no UV gradient and
/// therefore no tangent frame, so they keep their geometric normal.
double faceDiffuseWithNormalMap({
  required Vec3 geometricNormal,
  required Vec3 lightDirection,
  required List<Vec3> viewPositions,
  required List<Vec2> uvs,
  Vec3? sampledNormal,
}) {
  Vec3 normal = geometricNormal;

  if (sampledNormal != null && uvs.length == 3 && viewPositions.length == 3) {
    // Tangent from the triangle's position and UV derivatives.
    final e1 = Vec3(
      viewPositions[1].x - viewPositions[0].x,
      viewPositions[1].y - viewPositions[0].y,
      viewPositions[1].z - viewPositions[0].z,
    );
    final e2 = Vec3(
      viewPositions[2].x - viewPositions[0].x,
      viewPositions[2].y - viewPositions[0].y,
      viewPositions[2].z - viewPositions[0].z,
    );
    final du1 = uvs[1].x - uvs[0].x;
    final dv1 = uvs[1].y - uvs[0].y;
    final du2 = uvs[2].x - uvs[0].x;
    final dv2 = uvs[2].y - uvs[0].y;
    final determinant = du1 * dv2 - du2 * dv1;

    if (determinant.abs() > 1e-9) {
      final inverse = 1.0 / determinant;
      final tangent = Vec3(
        (e1.x * dv2 - e2.x * dv1) * inverse,
        (e1.y * dv2 - e2.y * dv1) * inverse,
        (e1.z * dv2 - e2.z * dv1) * inverse,
      );
      final bitangent = Vec3(
        (e2.x * du1 - e1.x * du2) * inverse,
        (e2.y * du1 - e1.y * du2) * inverse,
        (e2.z * du1 - e1.z * du2) * inverse,
      );

      Vec3 unit(Vec3 v) {
        final length = math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z);
        if (length < 1e-9) return v;
        return Vec3(v.x / length, v.y / length, v.z / length);
      }

      final t = unit(tangent);
      final b = unit(bitangent);
      final n = unit(geometricNormal);
      final perturbed = Vec3(
        t.x * sampledNormal.x + b.x * sampledNormal.y + n.x * sampledNormal.z,
        t.y * sampledNormal.x + b.y * sampledNormal.y + n.y * sampledNormal.z,
        t.z * sampledNormal.x + b.z * sampledNormal.y + n.z * sampledNormal.z,
      );
      normal = unit(perturbed);
    }
  }

  final normalLength = math.sqrt(
    normal.x * normal.x + normal.y * normal.y + normal.z * normal.z,
  );
  final lightLength = math.sqrt(
    lightDirection.x * lightDirection.x +
        lightDirection.y * lightDirection.y +
        lightDirection.z * lightDirection.z,
  );
  if (normalLength < 1e-9 || lightLength < 1e-9) return 1;

  final diffuse =
      ((normal.x * lightDirection.x +
                  normal.y * lightDirection.y +
                  normal.z * lightDirection.z) /
              (normalLength * lightLength))
          .abs();
  return 0.42 + diffuse * 0.58;
}

/// Whether a face's three UV corners land on (effectively) one texel.
///
/// True for flat-colour palette faces, which is most of a Synty model. Such a
/// triangle has no invertible UV-to-screen transform, so it cannot be drawn by
/// sampling across the triangle; it has to be filled with the single colour.
bool isDegenerateUvTriangle(List<Vec2> uvs, {double epsilon = 1e-6}) {
  if (uvs.length < 3) return true;
  final area =
      (uvs[1].x - uvs[0].x) * (uvs[2].y - uvs[0].y) -
      (uvs[2].x - uvs[0].x) * (uvs[1].y - uvs[0].y);
  return area.abs() < epsilon;
}

/// Screen-space signed area of a projected triangle.
///
/// Convention: an outward-facing surface of a solid projects to a *positive*
/// signed area under this renderer's Y-flipping projection, so a negative area
/// means the triangle is turned away from the camera.
///
/// Do not re-derive this from a single plane fixture: a lone two-sided triangle
/// tells you nothing about which side is "out", and getting this backwards
/// culls the outside of every closed model and shows you its interior.
/// test/renderer_geometry_test.dart pins it against a cube whose winding is
/// derived from outward geometric normals.
double triangleSignedArea(
  double ax,
  double ay,
  double bx,
  double by,
  double cx,
  double cy,
) {
  return (bx - ax) * (cy - ay) - (cx - ax) * (by - ay);
}

bool isBackFacingTriangle(
  double ax,
  double ay,
  double bx,
  double by,
  double cx,
  double cy,
) {
  return triangleSignedArea(ax, ay, bx, by, cx, cy) < 0;
}

/// Chooses which faces to draw and in what order: back-to-front over the
/// visible set, capped to [budget] by dropping the farthest faces. Depth-
/// priority beats the index stride this replaced, which sampled the mesh
/// uniformly and left holes everywhere.
List<int> selectRenderedFaceOrder({
  required List<double> depths,
  required List<bool> visible,
  required int budget,
}) {
  final order = <int>[];
  for (var index = 0; index < depths.length; index += 1) {
    if (visible[index]) order.add(index);
  }
  // Larger depth is farther from the camera, so descending is back-to-front.
  order.sort((a, b) => depths[b].compareTo(depths[a]));
  if (budget >= 0 && order.length > budget) {
    return order.sublist(order.length - budget);
  }
  return order;
}

enum AssetSortMode { path, name, size, modified, type }

extension AssetSortModeLabel on AssetSortMode {
  String get label => switch (this) {
    AssetSortMode.path => 'Path',
    AssetSortMode.name => 'Name',
    AssetSortMode.size => 'Size',
    AssetSortMode.modified => 'Modified',
    AssetSortMode.type => 'Type',
  };
}

/// Sorts a copy of [assets]. Ties always fall back to the relative path so the
/// order is total and does not wobble between rebuilds.
/// The catalog in display order.
///
/// Each asset's sort keys are computed once, before the sort, rather than
/// inside the comparator. Sorting 480,826 assets is about 9.1 million
/// comparisons, and lowercasing two paths in each of them allocated some 18
/// million strings: the pass took 6.7 s, during which the window is frozen,
/// against 0.8 s for the same order computed this way. The tie-break on
/// path is why the string was built even for the three modes that do not
/// otherwise look at it.
List<AssetItem> sortAssets(List<AssetItem> assets, AssetSortMode mode) {
  countUiStage('sort');
  final keyed = List<_SortKey>.generate(assets.length, (index) {
    final asset = assets[index];
    return _SortKey(
      asset: asset,
      path: asset.sortPathKey,
      text: switch (mode) {
        AssetSortMode.name => asset.name.toLowerCase(),
        AssetSortMode.type => asset.effectiveType,
        _ => '',
      },
    );
  }, growable: false);

  keyed.sort((a, b) {
    final primary = switch (mode) {
      AssetSortMode.path => 0,
      AssetSortMode.name => a.text.compareTo(b.text),
      // Largest first: when sorting by size you are usually hunting for the
      // heavy assets.
      AssetSortMode.size => b.asset.size.compareTo(a.asset.size),
      AssetSortMode.modified => b.asset.modified.compareTo(a.asset.modified),
      AssetSortMode.type => a.text.compareTo(b.text),
    };
    if (primary != 0) return primary;
    return a.path.compareTo(b.path);
  });

  return [for (final entry in keyed) entry.asset];
}

/// One asset with its sort keys already computed.
class _SortKey {
  const _SortKey({
    required this.asset,
    required this.path,
    required this.text,
  });

  final AssetItem asset;

  /// The tie-break, lower-cased once.
  final String path;

  /// The primary key for the two modes that sort on text; empty otherwise.
  final String text;
}

enum RenderMode { textured, solid, wireframe }

enum LightingMode { corner, top, unlit }

class _Projected {
  const _Projected(this.x, this.y, this.z);
  final double x;
  final double y;
  final double z;
}

class VerticalResizeHandle extends StatelessWidget {
  const VerticalResizeHandle({required this.onDrag, super.key});

  final ValueChanged<double> onDrag;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (details) => onDrag(details.delta.dx),
        child: Container(
          width: 12,
          decoration: BoxDecoration(
            color: const Color(0xffeef1f6),
            border: Border(
              left: BorderSide(color: Colors.black.withValues(alpha: .08)),
              right: BorderSide(color: Colors.black.withValues(alpha: .08)),
            ),
          ),
          child: Center(
            child: Container(
              width: 3,
              height: 42,
              decoration: BoxDecoration(
                color: Colors.black26,
                borderRadius: BorderRadius.circular(99),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class AssetDetailsPanel extends StatelessWidget {
  const AssetDetailsPanel({
    required this.item,
    required this.allAssets,
    required this.catalogRevision,
    required this.onActivateAsset,
    this.rigBones = const {},
    this.audition,
    this.onAudition,
    super.key,
  });

  final AssetItem item;
  final List<AssetItem> allAssets;
  final int catalogRevision;
  final ValueChanged<AssetItem> onActivateAsset;

  /// The bone names behind each rig signature, for the pairing lists.
  final Map<String, List<String>> rigBones;

  /// The pairing currently being tried out, if any.
  final AssetItem? audition;

  /// Start or stop an audition. Null when the panel is shown somewhere that
  /// has no preview to play it in.
  final ValueChanged<AssetItem?>? onAudition;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xfff8fafc),
        border: Border.all(color: Colors.black12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: ListView(
          children: [
            Text(
              item.name,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            CopyablePathText(
              path: item.path,
              style: const TextStyle(color: Colors.black54),
            ),
            const SizedBox(height: 14),
            DetailRow(
              label: 'Type',
              value: '${item.effectiveType} / ${item.ext}',
            ),
            DetailRow(label: 'Source', value: item.sourceName),
            DetailRow(
              label: 'Folder',
              value: isZipVirtualPath(item.path)
                  ? item.relativePath
                  : parentPath(item.path),
              isPath: true,
              // The details panel is narrow and these paths are long. Two
              // lines cut a zip entry path down to something unreadable;
              // four fits the ones that actually occur.
              pathMaxLines: 4,
            ),
            DetailRow(label: 'Size', value: formatBytes(item.size)),
            DetailRow(
              label: 'Modified',
              value: item.modified.toLocal().toString(),
            ),
            const SizedBox(height: 12),
            const Text('Tags', style: TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: item.tags.map((tag) => Chip(label: Text(tag))).toList(),
            ),
            TwinFormatsList(
              item: item,
              allAssets: allAssets,
              onActivateAsset: onActivateAsset,
            ),
            RigPairingList(
              item: item,
              allAssets: allAssets,
              rigBones: rigBones,
              audition: audition,
              onAudition: onAudition,
              onActivateAsset: onActivateAsset,
            ),
            if (item.type == 'model') ...[
              const SizedBox(height: 14),
              ModelTextureDiagnostics(
                asset: item,
                allAssets: allAssets,
                catalogRevision: catalogRevision,
                onActivateAsset: onActivateAsset,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The same model in other formats, and the ones that might be it.
///
/// Shown only when there is something to show. A pack ships one FBX zip and
/// up to seven Unreal zips of the same models, so the Unreal line is usually
/// a count with the containers under it rather than seven separate lines.
class TwinFormatsList extends StatelessWidget {
  const TwinFormatsList({
    required this.item,
    required this.allAssets,
    required this.onActivateAsset,
    super.key,
  });

  final AssetItem item;
  final List<AssetItem> allAssets;
  final ValueChanged<AssetItem> onActivateAsset;

  @override
  Widget build(BuildContext context) {
    if (!twinEligible(item)) return const SizedBox.shrink();
    final twins = twinIndexFor(allAssets).twinsOf(item);
    if (twins.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (twins.same.isNotEmpty) ...[
          const SizedBox(height: 14),
          const Text(
            'Same model, other formats',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          ..._formatLines(twins.same, false),
        ],
        if (twins.possible.isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text(
            'Possibly the same model',
            style: TextStyle(fontWeight: FontWeight.w700, color: Colors.black54),
          ),
          const Text(
            'Same file name, a pack name that does not quite match.',
            style: TextStyle(fontSize: 11, color: Colors.black54),
          ),
          const SizedBox(height: 4),
          ..._formatLines(twins.possible, true),
        ],
      ],
    );
  }

  List<Widget> _formatLines(List<AssetItem> twins, bool uncertain) {
    final byExt = <String, List<AssetItem>>{};
    for (final twin in twins) {
      byExt.putIfAbsent(twin.ext.toUpperCase(), () => []).add(twin);
    }
    final extensions = byExt.keys.toList()..sort();
    return [
      for (final ext in extensions)
        _TwinFormatLine(
          label: byExt[ext]!.length == 1
              ? ext
              : '$ext x${byExt[ext]!.length}',
          twins: byExt[ext]!,
          uncertain: uncertain,
          onActivateAsset: onActivateAsset,
        ),
    ];
  }
}

class _TwinFormatLine extends StatelessWidget {
  const _TwinFormatLine({
    required this.label,
    required this.twins,
    required this.uncertain,
    required this.onActivateAsset,
  });

  final String label;
  final List<AssetItem> twins;
  final bool uncertain;
  final ValueChanged<AssetItem> onActivateAsset;

  @override
  Widget build(BuildContext context) {
    final colour = uncertain ? Colors.black54 : null;
    if (twins.length == 1) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          children: [
            SizedBox(
              width: 72,
              child: Text(
                label,
                style: TextStyle(fontSize: 12, color: colour),
              ),
            ),
            Expanded(
              child: InkWell(
                onTap: () => onActivateAsset(twins.single),
                child: Text(
                  containerDisplayName(twins.single),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: uncertain ? Colors.black54 : Colors.blue.shade800,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(left: 16, bottom: 4),
        dense: true,
        visualDensity: VisualDensity.compact,
        title: Text(label, style: TextStyle(fontSize: 12, color: colour)),
        children: [
          for (final twin in twins)
            InkWell(
              onTap: () => onActivateAsset(twin),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    containerDisplayName(twin),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: uncertain ? Colors.black54 : Colors.blue.shade800,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The other half of a pairing: the clips that drive this model, or the
/// models this clip drives.
///
/// Built from rig signatures, so the question answered is "do these two rigs
/// hold the same bones" rather than "do these two files carry the same
/// family label". Nothing is shown for a file with no rig -- an empty
/// heading on every prop in the library would be noise.
class RigPairingList extends StatelessWidget {
  const RigPairingList({
    required this.item,
    required this.allAssets,
    required this.rigBones,
    required this.onActivateAsset,
    this.audition,
    this.onAudition,
    super.key,
  });

  final AssetItem item;
  final List<AssetItem> allAssets;
  final Map<String, List<String>> rigBones;
  final AssetItem? audition;
  final ValueChanged<AssetItem?>? onAudition;
  final ValueChanged<AssetItem> onActivateAsset;

  @override
  Widget build(BuildContext context) {
    final signature = item.rigSignature;
    if (signature == null || signature.isEmpty || rigBones.isEmpty) {
      return const SizedBox.shrink();
    }
    final isClip = item.effectiveType == 'animation';
    if (!isClip && item.modelKind != 'mesh') return const SizedBox.shrink();

    final index = rigIndexFor(allAssets, rigBones);
    final found = isClip ? index.modelsFor(item) : index.clipsFor(item);
    if (found.isEmpty) return const SizedBox.shrink();

    final heading = isClip
        ? 'Models this clip drives (${found.length})'
        : 'Animations for this model (${found.length})';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 14),
        Text(heading, style: const TextStyle(fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        SizedBox(
          // A fixed height inside the panel's own ListView: an unbounded
          // list inside a scrolling list has no height to lay out in, and
          // the Sidekick rig has 346 clips, so this is a builder.
          height: 240,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.white,
              border: Border.all(color: Colors.black12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: ListView.builder(
              itemCount: found.length,
              itemBuilder: (context, position) {
                final other = found[position];
                final playing = audition?.path == other.path;
                return _RigPairingRow(
                  other: other,
                  playing: playing,
                  onPlay: onAudition == null
                      ? null
                      : () => onAudition!(playing ? null : other),
                  onOpen: () => onActivateAsset(other),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _RigPairingRow extends StatelessWidget {
  const _RigPairingRow({
    required this.other,
    required this.playing,
    required this.onPlay,
    required this.onOpen,
  });

  final AssetItem other;
  final bool playing;
  final VoidCallback? onPlay;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Row(
        children: [
          if (onPlay != null)
            IconButton(
              tooltip: playing ? 'Stop' : 'Audition this pairing',
              visualDensity: VisualDensity.compact,
              icon: Icon(
                playing ? Icons.stop_circle_outlined : Icons.play_circle_outline,
                size: 18,
              ),
              onPressed: onPlay,
            ),
          Expanded(
            child: InkWell(
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      other.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: playing ? FontWeight.w700 : FontWeight.w400,
                      ),
                    ),
                    Text(
                      containerDisplayName(other),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Colors.black54,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A path that may not fit its column: shows the full value on hover and
/// offers a one-click copy, so a truncated path is still usable.
class CopyablePathText extends StatelessWidget {
  const CopyablePathText({
    required this.path,
    this.maxLines = 2,
    this.style,
    super.key,
  });

  final String path;
  final int maxLines;
  final TextStyle? style;

  /// Trims from the *front* until the text fits.
  ///
  /// Two long paths under the same root differ at the end, so cutting the tail
  /// renders them identical on screen -- which is exactly what the source
  /// folder list used to do.
  String fitPathToWidth(String value, double width, TextStyle? textStyle) {
    bool fits(String candidate) {
      final painter = TextPainter(
        text: TextSpan(text: candidate, style: textStyle),
        maxLines: maxLines,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: width);
      return !painter.didExceedMaxLines;
    }

    if (width <= 0 || width.isInfinite || fits(value)) return value;
    // A path tail has no spaces, so without a break opportunity it cannot wrap
    // and only one line's worth survives however many lines are allowed.

    // Binary search for the shortest head that has to go.
    var low = 0;
    var high = value.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (fits(breakableAtSeparators('...${value.substring(mid)}'))) {
        high = mid;
      } else {
        low = mid + 1;
      }
    }
    // Prefer cutting at a folder boundary: "...\FBX\wall.fbx" reads better
    // than "...BX\wall.fbx".
    final separator = value.indexOf(RegExp(r'[\\/]'), low);
    if (separator >= 0 &&
        fits(breakableAtSeparators('...${value.substring(separator)}'))) {
      return '...${value.substring(separator)}';
    }
    return '...${value.substring(low)}';
  }

  /// Inserts zero-width spaces after path separators so a long path can wrap
  /// at folder boundaries instead of being stuck on one line.
  static String breakableAtSeparators(String value) =>
      value.replaceAllMapped(RegExp(r'[\\/]'), (match) => '${match[0]}\u200b');

  @override
  Widget build(BuildContext context) {
    final effectiveStyle = style ?? DefaultTextStyle.of(context).style;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Tooltip(
            message: path,
            waitDuration: const Duration(milliseconds: 400),
            child: LayoutBuilder(
              builder: (context, constraints) => Text(
                breakableAtSeparators(
                  fitPathToWidth(path, constraints.maxWidth, effectiveStyle),
                ),
                maxLines: maxLines,
                overflow: TextOverflow.ellipsis,
                style: style,
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        IconButton(
          tooltip: 'Copy full path',
          icon: const Icon(Icons.content_copy, size: 16),
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          padding: EdgeInsets.zero,
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: path));
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Copied: $path'),
                duration: const Duration(seconds: 2),
              ),
            );
          },
        ),
      ],
    );
  }
}

class DetailRow extends StatelessWidget {
  const DetailRow({
    required this.label,
    required this.value,
    this.isPath = false,
    this.pathMaxLines = 2,
    super.key,
  });

  final String label;
  final String value;

  /// Render the value as a hoverable, copyable path.
  final bool isPath;

  /// How many lines a path may use before it is trimmed from the front.
  final int pathMaxLines;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.black54,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(
            child: isPath
                ? CopyablePathText(path: value, maxLines: pathMaxLines)
                : Text(value),
          ),
        ],
      ),
    );
  }
}

class ModelTextureDiagnostics extends StatefulWidget {
  const ModelTextureDiagnostics({
    required this.asset,
    required this.allAssets,
    required this.catalogRevision,
    required this.onActivateAsset,
    super.key,
  });

  final AssetItem asset;
  final List<AssetItem> allAssets;
  final int catalogRevision;
  final ValueChanged<AssetItem> onActivateAsset;

  @override
  State<ModelTextureDiagnostics> createState() =>
      _ModelTextureDiagnosticsState();
}

class _ModelTextureDiagnosticsState extends State<ModelTextureDiagnostics> {
  // Held in state, never built inline: creating this future in build() made
  // every unrelated rebuild re-run the FBX importer.
  Future<List<TextureDiscoveryEntry>>? referencesFuture;
  Future<MeshModel>? meshFuture;

  @override
  void initState() {
    super.initState();
    referencesFuture = _loadReferences();
    meshFuture = _loadMesh();
  }

  @override
  void didUpdateWidget(covariant ModelTextureDiagnostics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.asset.id != widget.asset.id ||
        oldWidget.catalogRevision != widget.catalogRevision) {
      referencesFuture = _loadReferences();
      meshFuture = _loadMesh();
    }
  }

  Future<List<TextureDiscoveryEntry>>? _loadReferences() {
    if (widget.asset.ext != 'fbx') return null;
    return loadModelTextureReferenceEntries(widget.asset, widget.allAssets);
  }

  /// The mesh itself, so the panel can tell "this material is a flat colour"
  /// apart from "this model's textures are missing". Shares the cached import.
  Future<MeshModel>? _loadMesh() {
    if (!previewableModelExts.contains(widget.asset.ext)) return null;
    return MeshLoadCache.load(widget.asset, allAssets: widget.allAssets);
  }

  @override
  Widget build(BuildContext context) {
    final asset = widget.asset;
    final allAssets = widget.allAssets;
    final onActivateAsset = widget.onActivateAsset;
    final nearby = findNearbyTextures(asset, allAssets);
    if (previewableModelExts.contains(asset.ext)) {
      return FutureBuilder<MeshModel>(
        future: meshFuture,
        builder: (context, meshSnapshot) =>
            FutureBuilder<List<TextureDiscoveryEntry>>(
              future: referencesFuture,
              builder: (context, snapshot) {
                final referenced =
                    snapshot.data ?? const <TextureDiscoveryEntry>[];
                final pathKeys = referenced
                    .where((entry) => entry.copyPath.isNotEmpty)
                    .map((entry) => normalizePathKey(entry.copyPath))
                    .toSet();
                final nearbyEntries = nearby
                    .where(
                      (texture) =>
                          !pathKeys.contains(normalizePathKey(texture.path)),
                    )
                    .map(
                      (texture) => TextureDiscoveryEntry(
                        label: texture.relativePath,
                        copyPath: texture.path,
                        jumpAsset: texture,
                      ),
                    )
                    .toList();
                final combined = [...referenced, ...nearbyEntries];
                return TextureDiscoveryBox(
                  title: snapshot.connectionState == ConnectionState.done
                      ? 'Texture discovery'
                      : 'Texture discovery...',
                  message: combined.isEmpty
                      ? 'No texture references and no nearby candidates.'
                      : '${referenced.length} model references · '
                            '${nearby.length} nearby scanned candidates.',
                  entries: combined,
                  onActivateAsset: onActivateAsset,
                  mesh: snapshot.connectionState == ConnectionState.done
                      ? meshSnapshot.data
                      : null,
                );
              },
            ),
      );
    }
    return TextureDiscoveryBox(
      title: 'Texture discovery',
      message: nearby.isEmpty
          ? 'No scanned nearby textures found. For FBX this usually means textures are embedded, missing, or in a folder not scanned yet.'
          : '${nearby.length} nearby texture candidates found.',
      entries: nearby
          .map(
            (texture) => TextureDiscoveryEntry(
              label: texture.relativePath,
              copyPath: texture.path,
              jumpAsset: texture,
            ),
          )
          .toList(),
      onActivateAsset: onActivateAsset,
    );
  }
}

/// A texture reference, with the file name kept readable.
///
/// These are long -- a zip entry path runs to a hundred characters -- and the
/// panel is narrow, so a single ellipsised line showed the folders and cut off
/// the one part that identifies the file. The name goes on its own line and
/// the folders sit under it, dimmed, wrapping if there is room.
class TextureEntryLabel extends StatelessWidget {
  const TextureEntryLabel({
    required this.label,
    required this.linked,
    super.key,
  });

  final String label;

  /// Whether this points at an asset the panel can jump to.
  final bool linked;

  @override
  Widget build(BuildContext context) {
    final (folder, name) = splitTextureLabel(label);
    final linkColor = Theme.of(context).colorScheme.primary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.w600,
            color: linked ? linkColor : Colors.black87,
            decoration: linked ? TextDecoration.underline : TextDecoration.none,
          ),
        ),
        if (folder.isNotEmpty)
          Text(
            folder,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, color: Colors.black45),
          ),
      ],
    );
  }
}

/// Splits a texture reference into (folders, file name).
///
/// Handles the arrow form the resolver writes ("asked -> found") by keeping
/// the resolved side, and the trailing marker it adds ("(missing)") by leaving
/// it on the name, where it is the point.
(String, String) splitTextureLabel(String label) {
  var value = label.trim();
  final arrow = value.lastIndexOf(' -> ');
  if (arrow >= 0) value = value.substring(arrow + 4).trim();
  final separator = value.lastIndexOf(RegExp(r'[\\/]'));
  if (separator < 0) return ('', value);
  return (value.substring(0, separator), value.substring(separator + 1));
}

class TextureDiscoveryEntry {
  const TextureDiscoveryEntry({
    required this.label,
    required this.copyPath,
    this.resolved = true,
    this.jumpAsset,
  });

  final String label;
  final String copyPath;

  /// Whether the reference points at a texture that actually exists. Callers
  /// must read this rather than parsing [label], which is display text.
  final bool resolved;
  final AssetItem? jumpAsset;
}

/// Shows an asset in Windows Explorer, selecting it where possible.
///
/// A zip entry has no folder of its own, so the archive is revealed instead --
/// which is where you would go to extract it anyway.
Future<void> revealAssetInExplorer(AssetItem asset) async {
  final zip = parseZipVirtualPath(asset.path);
  final target = zip?.zipPath ?? asset.path;
  if (!File(target).existsSync()) {
    // Fall back to the containing folder: a stale catalog row still tells you
    // roughly where to look.
    final folder = parentPath(target);
    if (Directory(folder).existsSync()) {
      await Process.run('explorer.exe', [folder]);
    }
    return;
  }
  // `/select,` needs the path as one argument and backslashes throughout.
  await Process.run('explorer.exe', [
    '/select,${target.replaceAll('/', chr92)}',
  ]);
}

/// The path separator Explorer insists on, kept out of string literals so a
/// patching script cannot mangle it.
final chr92 = String.fromCharCode(92);

/// Whether an asset is a model with a skeleton in it.
///
/// The useful sense of "character": a rigged mesh, as opposed to a prop, a
/// building, or a clip with no geometry. Read from the bones, so a static mesh
/// named `SK_Chr_Attach_Helmet_01` is correctly not one.
bool assetIsCharacterModel(AssetItem asset) {
  if (asset.effectiveType != 'model') return false;
  final rig = asset.rigFamily;
  return rig != null && rig != RigFamily.none.name;
}

/// Whether a rescan found the same file it saw last time.
///
/// Modified time and size together. Either alone is too weak: a re-export can
/// land on the same byte count, and copying a file about changes its timestamp
/// without changing a thing inside it. Both matching is the signal that
/// everything already learned about it still holds.
bool assetLooksUnchanged(AssetItem fresh, AssetItem known) =>
    fresh.size == known.size &&
    fresh.modified.millisecondsSinceEpoch ==
        known.modified.millisecondsSinceEpoch;

/// The fresh scan results with what an earlier catalog already knew about the
/// same files copied across. Matched by id, which is built from the source
/// root and relative path and so survives a rescan.
///
/// Only for files that have not changed. What is carried is all *derived from
/// the bytes* -- which kind of model it is, which rig, which images it
/// asks for -- so a file that has been re-exported has to be re-derived or
/// the catalog states something about it that was true of a different file.
/// An earlier version carried it regardless, reasoning that a probe is cheap
/// to be wrong about; it is not, because classification is persisted and only
/// ever computed when absent, so one wrong answer never heals.
///
/// `ignored` is carried either way. That is the user's decision about a path,
/// not a fact about the bytes, and re-exporting a file they hid is no reason
/// to put it back in front of them.
///
/// Pass `force` to re-derive everything. That is for when the *derivation*
/// has changed rather than the files -- a better probe, a new rig family --
/// which no comparison of timestamps can detect.
List<AssetItem> carryClassification(
  List<AssetItem> fresh,
  Map<String, AssetItem> remembered, {
  bool force = false,
}) {
  for (final asset in fresh) {
    final known = remembered[asset.id];
    if (known == null) continue;
    // Deliberately not conditional: an ignore is about the path.
    if (known.ignored) asset.ignored = true;
    if (force || !assetLooksUnchanged(asset, known)) continue;
    asset.modelKind ??= known.modelKind;
    asset.rigFamily ??= known.rigFamily;
    // The link between a texture and the models that use it, learned only by
    // importing a model. Dropping it meant re-importing the library.
    asset.referencedByModel =
        asset.referencedByModel || known.referencedByModel;
  }
  return fresh;
}

/// How much a rescan was able to keep, for the status line.
///
/// Worth reporting rather than inferring: "4 changed" is the difference
/// between a rescan that cost nothing and one that has just thrown away a
/// day of probing.
class CarryTally {
  const CarryTally({
    required this.unchanged,
    required this.changed,
    required this.added,
  });

  final int unchanged;
  final int changed;
  final int added;

  String get summary {
    final parts = <String>[
      if (unchanged > 0) '$unchanged unchanged',
      if (changed > 0) '$changed changed',
      if (added > 0) '$added new',
    ];
    return parts.isEmpty ? 'nothing to compare' : parts.join(', ');
  }
}

CarryTally tallyCarry(
  List<AssetItem> fresh,
  Map<String, AssetItem> remembered, {
  bool force = false,
}) {
  var unchanged = 0;
  var changed = 0;
  var added = 0;
  for (final asset in fresh) {
    final known = remembered[asset.id];
    if (known == null) {
      added += 1;
    } else if (!force && assetLooksUnchanged(asset, known)) {
      unchanged += 1;
    } else {
      changed += 1;
    }
  }
  return CarryTally(unchanged: unchanged, changed: changed, added: added);
}

/// Whether an asset passes the rig filter.
///
/// `all` passes everything. `compatible` keeps only files built on the same
/// skeleton as the chosen animation character, which is the difference between
/// "247 clips, most of which will not work" and a list you can trust. A file
/// nothing has probed yet is kept, because hiding it would be a claim the
/// catalog cannot make.
bool assetPassesRigFilter({
  required AssetItem asset,
  required String rigFilter,
  required String? characterRig,
  String? characterContainer,
  String? characterSignature,
  RigIndex? rigIndex,
}) {
  if (rigFilter == 'all') return true;
  if (asset.rigFamily == null) return true;
  if (rigFilter == 'compatible') {
    if (characterRig == null) return true;
    // Bones first, where both rigs are known: the family is a label with
    // four values and the signature is the thing itself. This is what lets
    // the Dogs pack pair with its own clips without the container stopgap,
    // and what keeps two unrelated `other` rigs apart even inside one zip.
    final byBones = rigIndex?.compatible(characterSignature, asset.rigSignature);
    if (byBones != null) return byBones;
    final assetFamily = rigFamilyByName(asset.rigFamily);
    final characterFamily = rigFamilyByName(characterRig);
    // The container is only consulted for an unnamed rig, and reading it per
    // asset is not free -- this runs once per asset in the list on every
    // keystroke.
    final unnamed =
        assetFamily == RigFamily.other || characterFamily == RigFamily.other;
    return rigFamiliesCompatible(
      assetFamily,
      characterFamily,
      containerA: unnamed ? assetContainerKey(asset) : null,
      containerB: unnamed ? characterContainer : null,
    );
  }
  return asset.rigFamily == rigFilter;
}

/// Reads a [RigFamily] back from its stored name.
RigFamily rigFamilyByName(String? name) {
  for (final family in RigFamily.values) {
    if (family.name == name) return family;
  }
  return RigFamily.none;
}

/// What one pass of the FBX probe learned about a file.
///
/// The classification pass crosses an isolate boundary and stores its answers
/// in one map, so the two facts share a string rather than needing a second
/// map threaded through every layer.
class FbxClassification {
  const FbxClassification({
    required this.kind,
    required this.rig,
    this.signature,
    this.bones = const [],
  });

  /// Reads the encoded form, in any of the three it has had: `kind`,
  /// `kind#rig`, and `kind#rig#signature#bone\u0001bone`. A catalog written
  /// before a field existed reads as null for it rather than failing.
  factory FbxClassification.decode(String value) {
    final parts = value.split('#');
    if (parts.length == 1) return FbxClassification(kind: value, rig: null);
    final bones = parts.length > 3 && parts[3].isNotEmpty
        ? parts[3].split('\u0001')
        : const <String>[];
    return FbxClassification(
      kind: parts[0],
      rig: parts[1],
      signature: parts.length > 2 && parts[2].isNotEmpty ? parts[2] : null,
      bones: bones,
    );
  }

  /// `mesh`, `animation`, or `unreadable`.
  final String kind;

  /// The [RigFamily] name, or null when the file was never probed for one.
  final String? rig;

  /// The rig's identity, from [rigSignatureOf]. Null for a file with no bones
  /// or one probed before signatures existed.
  final String? signature;

  /// The bone names behind [signature], so the names can be stored once per
  /// signature rather than once per file.
  final List<String> bones;

  String encode() {
    if (rig == null) return kind;
    if (signature == null) return '$kind#$rig';
    // The separator is a control character no bone name holds; `#` is already
    // taken by the field separator and `_` and `/` are common in rig names.
    return '$kind#$rig#$signature#${bones.join('\u0001')}';
  }
}

/// The skeleton a model or clip is built on.
///
/// Not derivable from the file name. `SK_` is Unreal's skeletal-mesh prefix
/// and Synty puts it on Polygon-rigged characters, `SM_Chr_Captain_Male_01`
/// turns out to be skinned, and the Sidekick rig is the Unreal mannequin with
/// extra bones. The bones are unambiguous where every naming convention here
/// is not.
enum RigFamily {
  /// Synty's own rig: `Root/Hips/Spine_01/UpperLeg_R`, around 50 bones.
  polygon,

  /// The Unreal mannequin plus Sidekick's attachment and IK bones.
  sidekick,

  /// The plain Unreal mannequin: `root/pelvis/spine_01/thigh_l`.
  unreal,

  /// A real skeleton Atlas has no name for.
  ///
  /// Not a failure to read the file: the bones are there and the file can be
  /// animated, they are simply not one of the three rigs above. The Dogs
  /// pack's 82-bone rig and Kenney's 58-bone Blender rigs are the examples
  /// here. 91 of the library's 796 clips land here, every one of them with a
  /// real skeleton, and before this they were stored as [none] and could
  /// never be paired with anything -- including the mesh shipped beside them
  /// on the very same rig.
  other,

  /// No bones at all. A prop. Nothing can animate it.
  none,
}

extension RigFamilyLabel on RigFamily {
  String get label => switch (this) {
    RigFamily.polygon => 'Polygon',
    RigFamily.sidekick => 'Sidekick',
    RigFamily.unreal => 'Unreal',
    RigFamily.other => 'Other rig',
    RigFamily.none => 'No rig',
  };
}

/// Classifies a rig from the marker bones the importer's probe reported, and
/// the number of bones it found.
///
/// One rule, mirrored exactly by `rig_family_from_markers` in
/// `work/atlas_mcp/atlas_mcp.py`; both are tested against
/// `work/atlas_mcp/fixtures/rig_families.json`, which owns it. Two
/// implementations of the same rule in two languages is the arrangement that
/// always drifts, and this one had: graded against which clip rig actually
/// names each character's bones, over 800 rigged characters, the Python rule
/// was right 786 times and this one 480 -- it called 303 rigged characters
/// rigless. The rule below is the Python one, plus the bone count and the
/// "two markers" test.
///
/// In order:
///
///  1. no bones at all is [RigFamily.none] -- a prop, whatever its names;
///  2. any Sidekick attachment or IK bone is [RigFamily.sidekick], first,
///     because a Sidekick rig carries every mannequin bone as well and would
///     otherwise read as plain Unreal;
///  3. **two or more** Polygon markers is [RigFamily.polygon];
///  4. **two or more** mannequin markers is [RigFamily.unreal];
///  5. anything else with bones is [RigFamily.other].
///
/// Two markers rather than one, because one generic name decided a family:
/// Kenney's 58-bone Blender rig shares exactly `Hips` with the Polygon rig and
/// nothing else, and 13 clips were stored as `polygon` on that basis.
RigFamily rigFamilyFromMarkers(
  Iterable<String> markers, {
  required int bones,
}) {
  if (bones <= 0) return RigFamily.none;
  final present = markers.toSet();
  if (present.any(
    (m) =>
        m == 'hipAttachFront' ||
        m == 'hipAttach_l' ||
        m == 'ik_hand_gun' ||
        m == 'ik_hand_root',
  )) {
    return RigFamily.sidekick;
  }
  var polygon = 0;
  var unreal = 0;
  for (final marker in present) {
    if (marker == 'Hips' ||
        marker == 'UpperLeg_R' ||
        marker == 'Clavicle_L' ||
        marker == 'Spine_01') {
      polygon += 1;
    } else if (marker == 'pelvis' ||
        marker == 'thigh_l' ||
        marker == 'clavicle_l' ||
        marker == 'spine_01') {
      unreal += 1;
    }
  }
  if (polygon >= 2) return RigFamily.polygon;
  if (unreal >= 2) return RigFamily.unreal;
  return RigFamily.other;
}

/// A rig's identity: the set of bone names it holds.
///
/// Lower-cased, so two exports of one rig that differ only in case are one
/// rig -- which is the whole finding behind the case-folded lookup. Sorted,
/// so the order the exporter happened to write them in cannot matter. Then
/// hashed, because the names themselves are stored once per signature in
/// `rig_bones` and every asset row only needs the key.
///
/// FNV-1a rather than a cryptographic hash: this is an identity key over
/// about fifty distinct rigs, not something anyone could want to forge, and
/// it is a dozen lines of arithmetic that Python computes identically with no
/// dependency added on either side. `work/atlas_mcp/fixtures/rig_signatures.json`
/// owns the definition and both languages are tested against it.
///
/// Empty for a file with no bones: a prop has no rig to identify.
String rigSignatureOf(Iterable<String> boneNames) {
  final names = <String>[];
  for (final name in boneNames) {
    if (name.isEmpty) continue;
    names.add(name.toLowerCase());
  }
  if (names.isEmpty) return '';
  names.sort();
  // FNV-1a, 64-bit. Dart's int is a signed 64-bit two's-complement value and
  // both operations wrap, which is the arithmetic FNV wants; Python masks to
  // the same 64 bits.
  var hash = -3750763034362895579; // 0xcbf29ce484222325 as a signed int64
  for (var index = 0; index < names.length; index += 1) {
    if (index > 0) hash = _fnvByte(hash, 0x0A);
    for (final unit in names[index].codeUnits) {
      hash = _fnvByte(hash, unit & 0xFF);
      if (unit > 0xFF) hash = _fnvByte(hash, (unit >> 8) & 0xFF);
    }
  }
  // Printed as unsigned, in two halves. `toUnsigned(64)` cannot help here:
  // there is no non-negative int64 for a value with the top bit set, so it
  // returns the negative number unchanged and `toRadixString` writes a minus
  // sign -- which is a signature Python would never produce, for the half of
  // all rigs whose hash happens to land above 2^63.
  final high = (hash >> 32) & 0xFFFFFFFF;
  final low = hash & 0xFFFFFFFF;
  final hex = high.toRadixString(16).padLeft(8, '0') +
      low.toRadixString(16).padLeft(8, '0');
  return hex.substring(0, 12);
}

int _fnvByte(int hash, int byte) => (hash ^ byte) * 0x100000001b3;

/// The family a loaded skeleton belongs to, read from its own bone names.
///
/// The catalog's `rig_family` column comes from the importer's `--probe`, but a
/// clip loaded for playback already carries its bones in memory, so its family
/// can be named without going back to the file.
RigFamily rigFamilyOfSkeleton(SkeletonAnimation skeleton) =>
    rigFamilyFromMarkers(
      skeleton.bones.map((bone) => bone.name),
      bones: skeleton.bones.length,
    );

// --- The texture the pack's author assigned ------------------------------
//
// 14% of the FBX meshes in this library name no texture at all. The War
// Robot is one: one material called `SciFiSpaceBase4`, zero texture
// references, and the material name does not encode the atlas either -- the
// atlas it is actually assigned is `Material_01_A`.
//
// The pack carries the answer somewhere else. Unity stores an authored
// chain: a .prefab names a material by GUID, the .mat names its `_MainTex`
// by GUID, and every .meta maps a GUID to a path. For the robot that chain
// resolves to PolygonSciFiSpace_Texture_01_A.png, which 42 of the pack's 43
// character prefabs are assigned, and 544 of its 662 prefabs overall.
//
// So this reads the answer where there is one, and guesses only where there
// is not -- and says on screen which of the two happened, because a wrong
// texture is worse than no texture: the tagging queue embeds the picture
// Atlas draws.

/// Where an inferred texture came from, worst to best.
enum TextureSource {
  /// Nothing was inferred. Flat colour.
  none,

  /// A filename rule. A guess, and labelled as one.
  guessed,

  /// The texture most of this pack's prefabs are assigned.
  packDefault,

  /// The texture this model's own prefab is assigned.
  prefab,
}

extension TextureSourceLabel on TextureSource {
  /// What the picker says in place of `Texture: auto`.
  String get label => switch (this) {
    TextureSource.prefab => "from the pack's prefab",
    TextureSource.packDefault => 'pack default',
    TextureSource.guessed => 'guessed',
    TextureSource.none => '',
  };
}

class InferredTexture {
  const InferredTexture({required this.path, required this.source});

  final String path;
  final TextureSource source;
}

/// Where a loaded mesh's texture came from, when it came from inference.
///
/// On the object rather than in it: [MeshModel] is copied by several
/// `with*` helpers, and a field would have to be threaded through every one
/// of them to survive. The copy that matters is the one `applyChosenTexture`
/// returns, and this is set on that.
final Expando<TextureSource> _inferredTextureSource =
    Expando<TextureSource>('inferred texture source');

TextureSource inferredTextureSourceOf(MeshModel mesh) =>
    _inferredTextureSource[mesh] ?? TextureSource.none;

void setInferredTextureSource(MeshModel mesh, TextureSource source) {
  _inferredTextureSource[mesh] = source;
}

/// What a Unity build says about its own materials.
class UnityTextureChain {
  const UnityTextureChain({
    required this.byModelStem,
    required this.dominant,
    required this.prefabsResolved,
    required this.prefabsTotal,
  });

  static const empty = UnityTextureChain(
    byModelStem: {},
    dominant: null,
    prefabsResolved: 0,
    prefabsTotal: 0,
  );

  /// Prefab stem (lower-cased, `sm_`/`sk_` stripped) to the project path of
  /// the texture its material assigns.
  final Map<String, String> byModelStem;

  /// The texture the most prefabs are assigned, where one is dominant
  /// enough to stand for the pack.
  final String? dominant;

  final int prefabsResolved;
  final int prefabsTotal;

  bool get isEmpty => byModelStem.isEmpty && dominant == null;
}

final _unityGuidPattern = RegExp(r'guid: ([0-9a-f]{32})');

/// The material slots that hold a model's base colour, best first.
///
/// `_MainTex` is Unity's built-in name and what the older packs use.
/// `_BaseMap` is URP's. `_Albedo_Map` is Synty's own shader, which the 2022
/// and later builds ship: of the 73 materials in Dungeon Realms 2022, 56
/// reference a texture and only 5 do it through `_MainTex`, so a reader
/// that knew only that name saw 17 of 1,529 prefabs and called an FX circle
/// the pack's atlas.
const _unityBaseTextureSlots = [
  '_MainTex',
  '_BaseMap',
  '_Albedo_Map',
  '_AlbedoMap',
  '_BaseColorMap',
];

final _unityBaseTexturePatterns = [
  for (final slot in _unityBaseTextureSlots)
    RegExp(
      '- $slot:' r'\s*\n\s*m_Texture: \{fileID: \d+(?:, guid: ([0-9a-f]{32}))?',
    ),
];
const _unityImageExtensions = {'png', 'tga', 'psd', 'jpg', 'jpeg'};

/// A prefab or FBX stem with Synty's mesh prefix removed.
///
/// The prefabs are named `SM_`, the skinned FBX `SK_`, and the same model
/// has both. Stripping the prefix matched 614 of 667 FBX in the SciFiSpace
/// source zip to a prefab.
String unityModelStem(String fileName) {
  var stem = twinStem(fileName);
  for (final prefix in const ['sm_', 'sk_']) {
    if (stem.startsWith(prefix)) {
      stem = stem.substring(prefix.length);
      break;
    }
  }
  return stem;
}

/// Reads a Unity build's prefab -> material -> `_MainTex` chain.
///
/// Plain YAML text inside an archive Atlas already opens. The files are not
/// in the catalog -- a `.meta` is type `other` and the scanner skips those --
/// so the archive is read directly.
UnityTextureChain readUnityTextureChain(String archivePath) {
  final cached = _unityChainCache[normalizePathKey(archivePath)];
  if (cached != null) return cached;
  final chain = _readUnityTextureChain(archivePath);
  if (_unityChainCache.length >= _maxUnityChainCacheEntries) {
    _unityChainCache.remove(_unityChainCache.keys.first);
  }
  _unityChainCache[normalizePathKey(archivePath)] = chain;
  return chain;
}

final _unityChainCache = <String, UnityTextureChain>{};
const _maxUnityChainCacheEntries = 24;

void resetUnityChainCache() {
  _unityChainCache.clear();
  resetUnitySidecarCache();
}

UnityTextureChain _readUnityTextureChain(String archivePath) {
  if (extensionOf(archivePath) == 'unitypackage') {
    return _readUnityPackageChain(archivePath);
  }
  final archive = _loadCachedArchive(archivePath);
  if (archive == null) return UnityTextureChain.empty;

  final guidToPath = <String, String>{};
  final materialEntries = <String, ArchiveFile>{};
  final prefabEntries = <ArchiveFile>[];
  for (final entry in archive.files) {
    if (!entry.isFile) continue;
    final name = entry.name.replaceAll('\\', '/');
    if (name.endsWith('.meta')) {
      final text = _unityEntryText(entry, 4096);
      if (text == null) continue;
      final guid = _unityGuidPattern.firstMatch(text)?.group(1);
      if (guid != null) {
        guidToPath[guid] = name.substring(0, name.length - 5);
      }
    } else if (name.endsWith('.mat')) {
      materialEntries[name] = entry;
    } else if (name.endsWith('.prefab')) {
      prefabEntries.add(entry);
    }
  }
  if (prefabEntries.isEmpty || materialEntries.isEmpty) {
    return UnityTextureChain.empty;
  }

  return _unityChainFrom(
    guidToPath: guidToPath,
    materials: materialEntries,
    prefabs: {
      for (final entry in prefabEntries) entry.name: entry,
    },
  );
}

/// The half both readers share: resolve every prefab through its materials,
/// count what the pack uses, and decide whether it has one default.
///
/// [materials] and [prefabs] are keyed by the path inside the pack -- the
/// entry name in a zip, the `pathname` line in a `.unitypackage`.
UnityTextureChain _unityChainFrom({
  required Map<String, String> guidToPath,
  required Map<String, ArchiveFile> materials,
  required Map<String, ArchiveFile> prefabs,
}) {
  final materialTexture = <String, String?>{};
  String? textureOf(String materialPath) {
    if (materialTexture.containsKey(materialPath)) {
      return materialTexture[materialPath];
    }
    final entry = materials[materialPath];
    final text = entry == null ? null : _unityEntryText(entry, 65536);
    String? answer;
    if (text != null) {
      for (final pattern in _unityBaseTexturePatterns) {
        final guid = pattern.firstMatch(text)?.group(1);
        final path = guid == null ? null : guidToPath[guid];
        if (path != null && _unityImageExtensions.contains(extensionOf(path))) {
          answer = path;
          break;
        }
      }
    }
    materialTexture[materialPath] = answer;
    return answer;
  }

  final usedByPrefabs = <String, int>{};
  final perPrefab = <String, Set<String>>{};
  var resolved = 0;
  for (final prefab in prefabs.entries) {
    final text = _unityEntryText(prefab.value, 1 << 20);
    if (text == null) continue;
    final textures = <String>{};
    for (final match in _unityGuidPattern.allMatches(text)) {
      final path = guidToPath[match.group(1)];
      if (path == null || !path.endsWith('.mat')) continue;
      final texture = textureOf(path);
      if (texture != null) textures.add(texture);
    }
    if (textures.isEmpty) continue;
    resolved += 1;
    for (final texture in textures) {
      usedByPrefabs[texture] = (usedByPrefabs[texture] ?? 0) + 1;
    }
    perPrefab[unityModelStem(prefab.key.split('/').last)] = textures;
  }
  if (resolved == 0) return UnityTextureChain.empty;

  String? dominant;
  var best = 0;
  for (final entry in usedByPrefabs.entries) {
    if (entry.value > best ||
        (entry.value == best && dominant != null && entry.key.compareTo(dominant) < 0)) {
      best = entry.value;
      dominant = entry.key;
    }
  }
  // Half the prefabs that resolve anything, or the pack has no one default.
  // SciFiCity's most-used texture covers 31 of 647 prefabs and the pack
  // really does spread across Signs, NeonSigns, Billboards and Road;
  // answering nothing there is the right answer, not a failure.
  if (dominant != null && best * 2 < resolved) dominant = null;
  // And the prefabs that resolved have to be a real share of the pack.
  // Otherwise a build whose materials this reader does not understand
  // answers confidently from the handful it did read -- which is how an FX
  // circle became Dungeon Realms' atlas on the strength of 17 prefabs out
  // of 1,529.
  if (dominant != null && resolved * 5 < prefabs.length) dominant = null;
  // And on more than a handful: the locomotion pack holds three
  // prefabs, and one of them agreeing with itself is not a default.
  if (dominant != null && resolved < 8) dominant = null;

  final byStem = <String, String>{};
  for (final entry in perPrefab.entries) {
    if (entry.value.length == 1) {
      byStem[entry.key] = entry.value.single;
      continue;
    }
    // A prefab can name several materials and so resolve several textures --
    // 14% of them in PolygonAncientEmpire. Atlas draws one texture, and
    // counting material references cannot break the tie, so the pack's own
    // default decides; where it is not among them, this prefab says nothing
    // and tier 2 answers.
    if (dominant != null && entry.value.contains(dominant)) {
      byStem[entry.key] = dominant;
    }
  }

  return UnityTextureChain(
    byModelStem: byStem,
    dominant: dominant,
    prefabsResolved: resolved,
    prefabsTotal: prefabs.length,
  );
}

/// The same chain out of a `.unitypackage`.
///
/// 83 of the 93 Unity builds here are this format and only 10 are zips, so
/// without this the authored answer covers 7 packs instead of about 90.
///
/// A `.unitypackage` is a gzipped tar: one directory per asset, *named by
/// the GUID*, holding `asset` (the bytes), `asset.meta` and `pathname` (one
/// line, the path the file had in the project). Two consequences. The
/// GUID-to-path map comes free -- no `.meta` parsing at all in this format.
/// And no entry name says what the file is, so the tar is walked once for
/// the pathnames and once for the bytes of the few that turn out to be
/// materials and prefabs.
///
/// Decompressed to a temporary file rather than to memory: the largest of
/// these is 364 MB compressed, and holding the whole tar would be worse
/// than writing it down once and reading it back.
UnityTextureChain _readUnityPackageChain(String packagePath) {
  final source = File(packagePath);
  if (!source.existsSync()) return UnityTextureChain.empty;
  final scratch = File(
    '${Directory.systemTemp.path}${Platform.pathSeparator}'
    'atlas_unitypackage_${source.statSync().modified.millisecondsSinceEpoch}_'
    '${packagePath.hashCode.toUnsigned(32).toRadixString(16)}.tar',
  );
  InputFileStream? packed;
  try {
    if (!scratch.existsSync()) {
      packed = InputFileStream(packagePath);
      final out = OutputFileStream(scratch.path);
      GZipDecoder().decodeStream(packed, out);
      out.closeSync();
      packed.closeSync();
      packed = null;
    }
  } catch (error) {
    fbxLog('Unpacking $packagePath failed: $error');
    try {
      packed?.closeSync();
    } catch (_) {}
    return UnityTextureChain.empty;
  }

  InputFileStream? tarStream;
  try {
    tarStream = InputFileStream(scratch.path);
    final tar = TarDecoder().decodeStream(tarStream);
    final guidToPath = <String, String>{};
    for (final entry in tar.files) {
      final name = entry.name.replaceAll('\\', '/');
      if (!name.endsWith('/pathname')) continue;
      final guid = name.substring(0, name.length - '/pathname'.length);
      final text = _unityEntryText(entry, 8192);
      if (text == null) continue;
      final line = const LineSplitter().convert(text).firstOrNull?.trim();
      if (line != null && line.isNotEmpty) guidToPath[guid] = line;
    }
    if (guidToPath.isEmpty) return UnityTextureChain.empty;

    final materialBytes = <String, ArchiveFile>{};
    final prefabEntries = <String, ArchiveFile>{};
    for (final entry in tar.files) {
      final name = entry.name.replaceAll('\\', '/');
      if (!name.endsWith('/asset')) continue;
      final guid = name.substring(0, name.length - '/asset'.length);
      final path = guidToPath[guid];
      if (path == null) continue;
      if (path.endsWith('.mat')) {
        materialBytes[path] = entry;
      } else if (path.endsWith('.prefab')) {
        prefabEntries[path] = entry;
      }
    }
    if (prefabEntries.isEmpty || materialBytes.isEmpty) {
      return UnityTextureChain.empty;
    }
    return _unityChainFrom(
      guidToPath: guidToPath,
      materials: materialBytes,
      prefabs: prefabEntries,
    );
  } catch (error) {
    fbxLog('Reading $packagePath failed: $error');
    return UnityTextureChain.empty;
  } finally {
    try {
      tarStream?.closeSync();
    } catch (_) {}
  }
}

String? _unityEntryText(ArchiveFile entry, int limit) {
  if (entry.size > limit) return null;
  try {
    return utf8.decode(archiveEntryBytes(entry), allowMalformed: true);
  } catch (error) {
    return null;
  }
}

/// The folders already searched for Unity sidecars, and what they hold.
final _unitySidecarsByFolder = <String, List<String>>{};

void resetUnitySidecarCache() => _unitySidecarsByFolder.clear();

/// Unity builds of [asset]'s product that are files on disk rather than
/// catalog entries.
///
/// 83 of the 93 Unity builds in this library are `.unitypackage`, and Atlas
/// does not index those: every entry inside one is named by a GUID, so the
/// rows would be thousands of unreadable names per pack. They sit beside the
/// source zip, so they are found by looking there.
List<String> unityPackageSidecarsFor(AssetItem asset) {
  final zip = parseZipVirtualPath(asset.path);
  final container = zip?.zipPath ?? asset.path;
  final cut = lastPathSeparator(container);
  if (cut <= 0) return const [];
  final folder = container.substring(0, cut);
  final product = twinProductKey(containerDisplayName(asset));
  if (product.isEmpty) return const [];

  final known = _unitySidecarsByFolder[normalizePathKey(folder)];
  final List<String> packages;
  if (known != null) {
    packages = known;
  } else {
    final found = <String>[];
    try {
      for (final entity in Directory(folder).listSync(followLinks: false)) {
        if (entity is! File) continue;
        if (extensionOf(entity.path) != 'unitypackage') continue;
        found.add(entity.path);
      }
    } catch (error) {
      fbxLog('Listing $folder for Unity packages failed: $error');
    }
    found.sort();
    _unitySidecarsByFolder[normalizePathKey(folder)] = found;
    packages = found;
  }

  return [
    for (final path in packages)
      if (twinProductKey(
              path.substring(lastPathSeparator(path) + 1)) ==
          product)
        path,
  ];
}

/// One asset from each Unity build in the catalog, by product key.
///
/// Built once per catalog revision. Walking the catalog here instead cost
/// every model that names no texture a pass over 480,826 rows, which is
/// most of why a forced re-embed measured 5,249 ms a model.
final Map<String, List<AssetItem>> _unityBuildsByProduct = {};
int? _unityBuildsIdentity;

Map<String, List<AssetItem>> _unityBuildIndex(List<AssetItem> allAssets) {
  final identity = identityHashCode(allAssets) ^ allAssets.length;
  if (_unityBuildsIdentity == identity) return _unityBuildsByProduct;
  _unityBuildsByProduct.clear();
  final seen = <String>{};
  for (final asset in allAssets) {
    final zip = parseZipVirtualPath(asset.path);
    if (zip == null) continue;
    final container = containerDisplayName(asset);
    if (!container.toLowerCase().contains('unity')) continue;
    if (!seen.add(normalizePathKey(zip.zipPath))) continue;
    final product = twinProductKey(container);
    if (product.isEmpty) continue;
    _unityBuildsByProduct.putIfAbsent(product, () => []).add(asset);
  }
  _unityBuildsIdentity = identity;
  return _unityBuildsByProduct;
}

void resetUnityBuildIndex() {
  _unityBuildsByProduct.clear();
  _unityBuildsIdentity = null;
}

/// The Unity builds of the same product as [asset], nearest first.
List<AssetItem> unityBuildsFor(AssetItem asset, List<AssetItem> allAssets) {
  final product = twinProductKey(containerDisplayName(asset));
  if (product.isEmpty) return const [];
  return _unityBuildIndex(allAssets)[product] ?? const [];
}

/// The image in [allAssets] whose name matches this Unity project path.
///
/// The chain gives `PolygonSciFiSpace/Textures/X.png` inside the Unity zip;
/// what Atlas can draw is the copy in the source zip, or that same entry.
AssetItem? _textureAssetFor(
  String unityPath,
  AssetItem model,
  List<AssetItem> allAssets,
) {
  final wanted = unityPath.split('/').last.toLowerCase();
  final container = assetContainerKey(model);
  // The index relinking already builds, bucketed by base name and by
  // container and rebuilt once per catalog revision. Walking the catalog
  // here instead took a tagging pass from about 150 models a minute to 9.9,
  // with the machine 89% idle -- not busy, waiting.
  final named = _textureIndexOf(allAssets).byBaseName[twinStem(wanted)];
  if (named == null || named.isEmpty) return null;
  for (final asset in named) {
    if (assetContainerKey(asset) == container) return asset;
  }
  return named.first;
}

/// The texture to draw a model with when the file itself names none.
///
/// Four tiers, first answer wins: the model's own prefab, the pack's
/// dominant assignment, a filename rule, nothing.
InferredTexture? findInferredTexture(
  AssetItem model,
  List<AssetItem> allAssets,
) {
  for (final build in unityBuildsFor(model, allAssets)) {
    final zip = parseZipVirtualPath(build.path);
    if (zip == null) continue;
    final chain = readUnityTextureChain(zip.zipPath);
    if (chain.isEmpty) continue;

    final own = chain.byModelStem[unityModelStem(model.name)];
    if (own != null) {
      final asset = _textureAssetFor(own, model, allAssets);
      if (asset != null) {
        return InferredTexture(path: asset.path, source: TextureSource.prefab);
      }
    }
    final dominant = chain.dominant;
    if (dominant != null) {
      final asset = _textureAssetFor(dominant, model, allAssets);
      if (asset != null) {
        return InferredTexture(
          path: asset.path,
          source: TextureSource.packDefault,
        );
      }
    }
  }

  // Then the Unity builds that are not catalog entries: the .unitypackage
  // files beside the source zip, which is 83 of the 93 Unity builds here.
  for (final package in unityPackageSidecarsFor(model)) {
    final chain = readUnityTextureChain(package);
    if (chain.isEmpty) continue;
    final own = chain.byModelStem[unityModelStem(model.name)];
    if (own != null) {
      final asset = _textureAssetFor(own, model, allAssets);
      if (asset != null) {
        return InferredTexture(path: asset.path, source: TextureSource.prefab);
      }
    }
    final dominant = chain.dominant;
    if (dominant != null) {
      final asset = _textureAssetFor(dominant, model, allAssets);
      if (asset != null) {
        return InferredTexture(
          path: asset.path,
          source: TextureSource.packDefault,
        );
      }
    }
  }

  final guessed = guessTextureByName(model, allAssets);
  return guessed == null
      ? null
      : InferredTexture(path: guessed.path, source: TextureSource.guessed);
}

/// The words in a container's name that say which pack it is.
///
/// The build words and the version runs are what differ between two builds
/// of one pack, so they say nothing about which pack it is; anything under
/// four letters is too short to be evidence.
Set<String> _packNameWords(String containerName) {
  var name = containerName.toLowerCase();
  final dot = name.lastIndexOf('.');
  if (dot > 0 && name.length - dot <= 15) name = name.substring(0, dot);
  return {
    for (final word in name.split(_nonAlphanumericPattern))
      if (word.length >= 4 &&
          !_twinBuildWords.contains(word) &&
          !_versionRunPattern.hasMatch(word))
        word,
  };
}

const _textureFolderNames = {'textures', '_textures'};
const _textureVariantFolders = {
  'alts',
  'alt',
  'fx',
  'fx_textures',
  'emissive',
  'normals',
  'masks',
  'skybox',
  'ui',
  'particles',
};
const _nonBaseTextureWords = [
  'mask',
  'emissive',
  'skybox',
  'flare',
  'dirt',
  'gradient',
  'glow',
  'trail',
  'normal',
  'roughness',
  'metallic',
  'specular',
];

/// The pack's base atlas, guessed from file names.
///
/// Only reached when no Unity build says otherwise. Validated against the
/// authored answer over the seven packs that have both: it agrees on five,
/// and the two it missed are why the rule reads as it does -- the word
/// `texture` is not required (PolygonNature's atlas is `PolygonNature_01.png`)
/// and a pack with no single base atlas gets no answer at all.
AssetItem? guessTextureByName(AssetItem model, List<AssetItem> allAssets) {
  final productTokens = _packNameWords(containerDisplayName(model));
  final candidates = <AssetItem>[];
  final depths = <String, int>{};
  // This model's own container only, through the helper that knows how the
  // texture index keys one -- `zip:<path>` or `root:<root>`, not the
  // catalog's container key. It also caches per container, which is the
  // shape of a tagging pass: hundreds of models from one pack in a row.
  // Walking the whole catalog here instead took a pass from about 150
  // models a minute to 9.9, with the machine 89% idle.
  for (final asset in _sameContainerTextures(model.path, allAssets)) {
    final parts = asset.path.replaceAll('\\', '/').toLowerCase().split('/');
    var anchor = -1;
    for (var i = 0; i < parts.length - 1; i += 1) {
      if (_textureFolderNames.contains(parts[i])) anchor = i;
    }
    if (anchor < 0) continue;
    final below = parts.sublist(anchor + 1, parts.length - 1);
    if (below.any(_textureVariantFolders.contains)) continue;
    final name = parts.last;
    if (textureChannelWord(name).isNotEmpty) continue;
    if (_nonBaseTextureWords.any(name.contains)) continue;
    candidates.add(asset);
    depths[asset.id] = below.length;
  }
  if (candidates.isEmpty) return null;

  // Does this file name say which pack it belongs to? Either spelling
  // counts: `Pack_Texture_01_A.png` in POLYGON_Pack names it in a word of
  // its own, and `PolygonSciFiSpace_Texture_01_A.png` glues the pack's two
  // words into one. Substring, both directions, over words long enough that
  // a coincidence is unlikely.
  int shared(AssetItem asset) {
    final stem = twinStem(asset.name).replaceAll(RegExp(r'[^a-z0-9]'), '');
    var count = 0;
    for (final word in productTokens) {
      if (stem.contains(word) || word.contains(stem)) count += 1;
    }
    return count;
  }

  // A name has to say which pack it belongs to, unless it is the only
  // candidate: a pack of Signs, NeonSigns and Billboards and nothing else
  // has no base atlas, and must answer nothing rather than pick one.
  final named = candidates.where((asset) => shared(asset) > 0).toList();
  final pool = candidates.length == 1 ? candidates : named;
  if (pool.isEmpty) return null;

  int endingRank(AssetItem asset) {
    final stem = twinStem(asset.name);
    if (stem.endsWith('_01_a')) return 3;
    if (stem.endsWith('_01')) return 2;
    if (stem.endsWith('_a')) return 1;
    return 0;
  }

  int compare(AssetItem a, AssetItem b) {
    final byDepth = (depths[a.id] ?? 0).compareTo(depths[b.id] ?? 0);
    if (byDepth != 0) return byDepth;
    final bySharing = shared(b).compareTo(shared(a));
    if (bySharing != 0) return bySharing;
    final byTokens = textureNameTokens(
      a.name,
    ).length.compareTo(textureNameTokens(b.name).length);
    if (byTokens != 0) return byTokens;
    final byEnding = endingRank(b).compareTo(endingRank(a));
    if (byEnding != 0) return byEnding;
    // Never scan order: a tie broken by chance is a different picture on
    // two machines with the same library.
    return normalizePathKey(a.path).compareTo(normalizePathKey(b.path));
  }

  final ranked = [...pool]..sort(compare);
  if (ranked.length > 1) {
    final first = ranked[0];
    final second = ranked[1];
    final tied = (depths[first.id] ?? 0) == (depths[second.id] ?? 0) &&
        shared(first) == shared(second) &&
        textureNameTokens(first.name).length ==
            textureNameTokens(second.name).length;
    // Two equally good base atlases means the pack has no default, and
    // picking by alphabet would be a coin toss baked into every render.
    if (tied) return null;
  }
  return ranked.first;
}

/// Whether a mesh is in the state an inferred texture is for: UVs to put one
/// on, and no texture of its own named, embedded or already applied.
bool meshWantsInferredTexture(MeshModel mesh) {
  if (mesh.faces.isEmpty) return false;
  var hasUvs = false;
  for (final face in mesh.faces) {
    if (face.uvs.isNotEmpty) {
      hasUvs = true;
      break;
    }
  }
  if (!hasUvs) return false;
  for (final material in mesh.materials) {
    // A model that names a texture which then fails to resolve is missing
    // one, not unnamed: the diagnostics report that, and covering it with a
    // guess would hide a real problem.
    if (material.textures.isNotEmpty) return false;
    if (material.resolvedTextures.isNotEmpty) return false;
    if (material.textureImage != null) return false;
  }
  return true;
}

// --- Twins: the same model in another format or another build ------------
//
// Half this library is the same models twice. 120,481 .uasset files carry
// 48,282 distinct names; 15,928 of those names also exist as an FBX or an
// OBJ, which covers 67,999 of the uassets -- 56%. Every DAE and every glTF
// has a same-name FBX or OBJ in its own pack, and so do 2,843 of the 3,035
// GLB. A Synty pack ships as one FBX zip beside up to seven Unreal zips of
// the same models.
//
// So the question "what is this file" often has a better answer in another
// file, and the one that matters most: a .uasset cannot be drawn, but its
// FBX twin can.

/// Words in a container name that say which build it is, not which pack.
const _twinBuildWords = {
  'sourcefiles',
  'source',
  'files',
  'unreal',
  'unity',
  'ue4',
  'ue5',
  'project',
  'projects',
};

/// The container's own name, for reading rather than for comparing.
///
/// [assetContainerKey] is a whole path, because two packs can be named the
/// same under different roots; the last segment is what a person calls it.
String containerDisplayName(AssetItem asset) {
  // From the asset's own path, not from the key: the key is lower-cased for
  // comparing, and a pack name shown in lower case reads as a different file
  // from the one on disk.
  final zip = parseZipVirtualPath(asset.path);
  final source = zip?.zipPath ?? assetContainerKey(asset);
  // The hoisted pattern, not `RegExp(...)` written here: this runs once per
  // asset while a catalog-wide index is built, and a pattern compiled per
  // call cost 4.7 s of frozen window on 480,826 assets.
  final cut = lastPathSeparator(source);
  final name = cut < 0 ? source : source.substring(cut + 1);
  return name.isEmpty ? source : name;
}

/// The product a container belongs to, as a word with no punctuation.
///
/// `POLYGON_SciFiSpace_SourceFiles.zip`, `POLYGON_SciFiSpace_Unreal_4_19.zip`
/// and `POLYGON_SciFi_Space_Unreal_5_4_v1_14_0.zip` are three builds of one
/// pack, and nothing but the name says so. Dropping the build words, the
/// version runs and every separator leaves `polygonscifispace` for all three.
String twinProductKey(String containerName) {
  // Memoised because this library holds 480,826 assets in a few hundred
  // containers: the answer for one container name is asked for once per
  // asset while any of the three catalog-wide indexes is built. The map is
  // bounded by the number of distinct container names, not by assets.
  final known = _twinProductKeyCache[containerName];
  if (known != null) return known;

  var name = containerName.toLowerCase();
  // A container is a zip, a .unitypackage, or a folder. Drop a trailing
  // extension of any kind: the format a pack arrived in is not part of which
  // pack it is, and the Unity builds sit beside the zips under one name.
  final dot = name.lastIndexOf('.');
  if (dot > 0 && name.length - dot <= 15) name = name.substring(0, dot);
  final words = name.split(_nonAlphanumericPattern);
  final buffer = StringBuffer();
  for (final word in words) {
    if (word.isEmpty) continue;
    if (_twinBuildWords.contains(word)) continue;
    // A version run: `v4`, `4`, `19`, `2019`, `v1`. Numbers never identify a
    // pack here, and every one of them differs between builds of one pack.
    if (_versionRunPattern.hasMatch(word)) continue;
    for (final unit in word.codeUnits) {
      if (unit >= 0x61 && unit <= 0x7A) buffer.writeCharCode(unit);
    }
  }
  final key = buffer.toString();
  _twinProductKeyCache[containerName] = key;
  return key;
}

/// A version run in a container's name: `v4`, `4`, `19`, `2019`, `v1`.
///
/// Hoisted, like the two patterns beside it. Compiling it inside the loop
/// above -- once per word, once per asset -- was most of a 4.7 s pause in
/// the window the first time a `.uasset` was clicked.
final _versionRunPattern = RegExp(r'^v?[0-9]+$');

/// One entry per distinct container name. Cleared only by the tests, which
/// is also why it is not an LRU: nothing in a session invalidates it,
/// because a container's name does not change while Atlas is open.
final _twinProductKeyCache = <String, String>{};

void resetTwinProductKeyCache() {
  _twinProductKeyCache.clear();
}

/// A file name with no extension, lower-cased.
String twinStem(String fileName) {
  final dot = fileName.lastIndexOf('.');
  final stem = dot <= 0 ? fileName : fileName.substring(0, dot);
  return stem.toLowerCase();
}

/// Unreal names that are not models and never pair with one.
///
/// Of the 120,481 uassets here, the ones left over after the models are
/// textures (`T_`, 13,965), materials, blueprints, physics assets and
/// skeletons. Pairing `T_Crate_01.uasset` with `Crate_01.fbx` would be a
/// different feature -- a texture is not another format of the model.
bool twinEligible(AssetItem asset) {
  if (asset.type != 'model' && asset.type != 'unreal') return false;
  if (asset.type != 'unreal') return true;
  final stem = twinStem(asset.name);
  if (stem.endsWith('_physicsasset') || stem.endsWith('_skeleton')) {
    return false;
  }
  for (final prefix in const ['t_', 'm_', 'mi_', 'mat_', 'mf_', 'bp_']) {
    if (stem.startsWith(prefix)) return false;
  }
  return true;
}

/// The key two files share when they are the same model: the product they
/// came from, and the name they were given. Empty when the asset cannot
/// take part.
String twinKeyFor(AssetItem asset) {
  if (!twinEligible(asset)) return '';
  final stem = twinStem(asset.name);
  if (stem.isEmpty) return '';
  return '${twinProductKey(containerDisplayName(asset))}|$stem';
}

/// Where the collapse setting is kept between runs.
const collapseVersionsKey = 'list.collapseVersions';

/// A list with one row per model instead of one row per file.
class CollapsedAssets {
  const CollapsedAssets({required this.rows, required this.membersById});

  /// The rows to show, in the order their groups first appeared.
  final List<AssetItem> rows;

  /// Every member of a group of two or more, by the id of the row shown for
  /// it, the shown row included. Groups of one are absent, so a lookup
  /// returning null means "this row is the only copy".
  final Map<String, List<AssetItem>> membersById;

  static const empty = CollapsedAssets(rows: [], membersById: {});
}

/// One row of the collapsed list: where it sits, and what stands for it.
class _GroupRow {
  const _GroupRow({
    required this.slot,
    required this.representative,
    required this.members,
  });

  /// The display position of the group: the slot of its first member, which
  /// is where [collapseAssetVersions] puts it.
  final int slot;
  final AssetItem representative;

  /// Null for a group of one, which is how [CollapsedAssets.membersById]
  /// records it.
  final List<AssetItem>? members;
}

/// How many staged edits make one pass over the row list cheaper than
/// splicing each of them into it.
///
/// A splice is a binary search and a move of the tail of two lists, so it
/// costs with the size of the list and with the number of edits. A pass
/// costs with the size of the list alone. On the real catalog's 360,814
/// rows, measured 2026-11-30 by `test/incremental_filter_cost_test.dart`,
/// per burst of changed assets:
///
///     assets changed   splicing   one pass
///                  1     6.1 ms    24.8 ms
///                  2    10.3 ms    24.0 ms
///                  4    19.3 ms    22.6 ms
///                  6    28.5 ms    23.6 ms
///                100   449.8 ms    23.9 ms
///
/// They meet around five changed assets, which stage six or seven edits:
/// most changes touch one row, some a group's row as well. An ignore toggle
/// is one asset and takes the splice; a coalesced sweep of texture verdicts
/// arrives in tens and takes the pass.
const defaultRowSpliceLimit = 6;

/// A derived list that can be patched for a changed asset.
///
/// Four things change an asset without changing the catalog -- an FBX
/// classification, a texture verdict, an ignore toggle, a model import --
/// and each one used to throw both derived lists away. Rebuilding them is a
/// filter pass and a collapse over the whole catalog, twice: 899 ms for the
/// unqueried list and 515 ms for a queried one on this library, measured
/// 2026-11-30, all of it on the UI thread for one texture verdict.
/// [ListRefreshCoalescer] caps how often that happens; this is what makes
/// it cheap. All four callers already know which assets changed.
///
/// What a patch costs instead: one [AssetFilterPass.matches] call per changed
/// asset, a comparison per file in its group (two to seven), and one edit to
/// the row list -- 4.0 ms per changed asset, 378x cheaper than the pair of
/// derivations it replaces. See [defaultRowSpliceLimit] for how a burst of
/// them is applied.
///
/// The derivation itself is unchanged -- [collapseAssetVersions] still does
/// the collapse, so there is one implementation of grouping, not two. What
/// this adds is the state needed to undo and redo one row of it:
/// [_member], a byte per asset saying whether it passed, and [_rowSlots],
/// the display position of each row, which is sorted and so searchable.
class AssetListView {
  AssetListView._({
    required this._ordered,
    required this._member,
    required this._rows,
    required this._rowSlots,
    required this._membersById,
    required this.collapse,
    required this.groupFor,
    required this.spliceLimit,
    required CollapsedAssets derived,
  }) : _collapsed = derived;

  /// Derives the list, and the state a patch needs.
  static AssetListView derive({
    required List<AssetItem> ordered,
    required AssetFilterPass pass,
    required bool collapse,
    required List<AssetItem> Function(String twinKey) groupFor,
    int spliceLimit = defaultRowSpliceLimit,
  }) {
    countUiStage('filter');
    final member = Uint8List(ordered.length);
    final matches = <AssetItem>[];
    for (var index = 0; index < ordered.length; index += 1) {
      final asset = ordered[index];
      asset.sortSlot = index;
      if (pass.matches(asset)) {
        member[index] = 1;
        matches.add(asset);
      }
    }

    // One row per model, where the user has asked for that. Done after
    // filtering rather than before it, so a filter still sees every file:
    // "characters with no texture" means the files, and only the rows the
    // answer is shown as are collapsed.
    final derived = collapse
        ? collapseAssetVersions(matches)
        : CollapsedAssets(
            rows: List<AssetItem>.unmodifiable(matches),
            membersById: const {},
          );

    final rows = List<AssetItem>.of(derived.rows);
    final rowSlots = List<int>.filled(rows.length, 0, growable: true);
    for (var index = 0; index < rows.length; index += 1) {
      final row = rows[index];
      var slot = row.sortSlot;
      for (final other in derived.membersById[row.id] ?? const <AssetItem>[]) {
        if (other.sortSlot < slot) slot = other.sortSlot;
      }
      rowSlots[index] = slot;
    }

    return AssetListView._(
      ordered: ordered,
      member: member,
      rows: rows,
      rowSlots: rowSlots,
      membersById: Map<String, List<AssetItem>>.of(derived.membersById),
      collapse: collapse,
      groupFor: groupFor,
      spliceLimit: spliceLimit,
      derived: derived,
    );
  }

  final List<AssetItem> _ordered;

  /// A byte per asset: whether it passed the filter. 480 KB on this library,
  /// against the tens of megabytes a set of ids would cost.
  final Uint8List _member;
  List<AssetItem> _rows;

  /// The display position of each row, ascending, so a row can be found by
  /// it. Strictly ascending: each asset belongs to exactly one group, so no
  /// two rows share a first member.
  List<int> _rowSlots;
  final Map<String, List<AssetItem>> _membersById;

  /// Whether rows stand for groups of files rather than single files.
  final bool collapse;

  /// Every file in a group, by [twinKeyFor] key. Called only when a patch
  /// needs it, because it builds an index over the whole catalog.
  final List<AssetItem> Function(String twinKey) groupFor;

  /// See [defaultRowSpliceLimit]. A parameter so that a test can hold one
  /// path or the other open.
  final int spliceLimit;

  CollapsedAssets? _collapsed;
  bool _stale = false;

  /// The rows to show. Rebuilt after a patch, which is a copy of the row
  /// list -- a millisecond or two against the 683 ms a re-derivation costs.
  CollapsedAssets get collapsed =>
      _collapsed ??= CollapsedAssets(
        rows: List<AssetItem>.unmodifiable(_rows),
        membersById: Map<String, List<AssetItem>>.unmodifiable(_membersById),
      );

  /// Whether [changed] can be patched in: every one of them, and every other
  /// file in its group, has to still sit where this view thinks it does.
  ///
  /// The check is one identity comparison per asset. It fails when something
  /// has re-sorted the catalog since, which leaves the slots stamped on these
  /// assets describing a list this view is not holding.
  bool canApply(Iterable<AssetItem> changed) {
    if (_stale) return false;
    for (final asset in changed) {
      if (!_placed(asset)) return false;
      if (!collapse) continue;
      final key = asset.twinKey;
      if (key.isEmpty) continue;
      for (final member in groupFor(key)) {
        if (!_placed(member)) return false;
      }
    }
    return true;
  }

  bool _placed(AssetItem asset) {
    final slot = asset.sortSlot;
    return slot >= 0 &&
        slot < _ordered.length &&
        identical(_ordered[slot], asset);
  }

  /// Patches the list for assets whose own fields changed.
  ///
  /// The whole burst in one pass, because the expensive part of changing a
  /// row is not finding it: inserting into 360,814 rows costs 3.0 ms,
  /// measured 2026-11-30, nearly all of it moving the tail of the list. Per
  /// changed asset a coalesced sweep of fifty verdicts would pay that fifty
  /// times; collected first, it is paid once however many arrive together.
  ///
  /// Returns false if it could not finish, in which case this view is not to
  /// be trusted again and the caller re-derives. Call [canApply] first.
  bool applyChanges(Iterable<AssetItem> changed, AssetFilterPass pass) {
    // Display slots whose row goes, and the rows that arrive, by the slot
    // each one takes.
    final removals = <int>{};
    final additions = <int, _GroupRow>{};
    for (final asset in changed) {
      _stage(asset, pass, removals, additions);
    }
    if (removals.isEmpty && additions.isEmpty) return true;
    if (removals.length + additions.length > spliceLimit) {
      _rebuildRows(removals, additions);
    } else {
      _spliceRows(removals, additions);
    }
    if (_stale) return false;
    _collapsed = null;
    return true;
  }

  void _stage(
    AssetItem asset,
    AssetFilterPass pass,
    Set<int> removals,
    Map<int, _GroupRow> additions,
  ) {
    final slot = asset.sortSlot;
    final was = _member[slot] != 0;
    final now = pass.matches(asset);
    // Most changes are invisible to the filters in force: a texture verdict
    // with the texture filter off, a classification with the type filter on
    // 'all'. Nothing to do, and nothing to redraw differently.
    if (was == now) return;
    _member[slot] = now ? 1 : 0;

    final key = collapse ? asset.twinKey : '';
    if (key.isEmpty) {
      // Its own row either way, so exactly one row moves in or out.
      if (now) {
        additions[slot] = _GroupRow(
          slot: slot,
          representative: asset,
          members: null,
        );
      } else {
        _stageRemoval(slot, removals, additions);
      }
      return;
    }

    // Its group's row may move, change which file it shows, appear, or go.
    final group = groupFor(key);
    final before = _groupRow(group, flipped: asset, flippedMatches: was);
    final after = _groupRow(group, flipped: asset, flippedMatches: now);
    if (before != null) _stageRemoval(before.slot, removals, additions);
    if (after != null) additions[after.slot] = after;
  }

  /// A row staged to arrive and then taken away again was never in the list,
  /// so it is dropped rather than recorded as a removal: two assets of one
  /// group changing in the same burst can do exactly that.
  void _stageRemoval(
    int slot,
    Set<int> removals,
    Map<int, _GroupRow> additions,
  ) {
    if (additions.remove(slot) != null) return;
    removals.add(slot);
  }

  /// Splices a few edits into the row list, each one a search and a move.
  ///
  /// Removals first, then arrivals, which is the order [_rebuildRows]
  /// resolves them in: a slot can be both, when a group keeps its place and
  /// changes which file it shows.
  void _spliceRows(Set<int> removals, Map<int, _GroupRow> additions) {
    for (final slot in removals) {
      final at = _rowIndexOfSlot(slot);
      if (at < 0) {
        assert(false, 'no row at display slot $slot');
        _stale = true;
        return;
      }
      _membersById.remove(_rows[at].id);
      _rows.removeAt(at);
      _rowSlots.removeAt(at);
    }
    for (final slot in additions.keys.toList()..sort()) {
      final row = additions[slot]!;
      var low = 0;
      var high = _rowSlots.length;
      while (low < high) {
        final middle = (low + high) >> 1;
        if (_rowSlots[middle] < slot) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      if (low < _rowSlots.length && _rowSlots[low] == slot) {
        assert(false, 'two rows at display slot $slot');
        _stale = true;
        return;
      }
      _rows.insert(low, row.representative);
      _rowSlots.insert(low, slot);
      final members = row.members;
      if (members != null) {
        _membersById[row.representative.id] = members;
      } else {
        _membersById.remove(row.representative.id);
      }
    }
  }

  /// Where the row for a display slot sits, or -1.
  int _rowIndexOfSlot(int slot) {
    var low = 0;
    var high = _rowSlots.length - 1;
    while (low <= high) {
      final middle = (low + high) >> 1;
      final found = _rowSlots[middle];
      if (found == slot) return middle;
      if (found < slot) {
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return -1;
  }

  /// One ordered merge of the staged edits into the row list.
  ///
  /// The rows are in slot order and so are the edits, so this is a walk of
  /// three sorted sequences: integer comparisons and two array writes per
  /// row, with the output length known before it starts. Hashing a set of
  /// slots once per row instead cost 56.5 ms a burst on the real catalog,
  /// measured 2026-11-30, which was worse than re-deriving a small list.
  void _rebuildRows(Set<int> removals, Map<int, _GroupRow> additions) {
    final arriving = additions.keys.toList()..sort();
    final departing = removals.toList()..sort();
    final length = _rows.length - departing.length + arriving.length;
    if (length <= 0) {
      if (departing.length != _rows.length || arriving.isNotEmpty) {
        assert(false, 'emptied the list with edits left over');
        _stale = true;
        return;
      }
      _membersById.clear();
      _rows = <AssetItem>[];
      _rowSlots = <int>[];
      return;
    }

    // Fixed length, so the merge never reallocates as it fills.
    final filler = arriving.isNotEmpty
        ? additions[arriving.first]!.representative
        : _rows.first;
    // Growable, because the next burst may be small enough to splice.
    final rows = List<AssetItem>.filled(length, filler, growable: true);
    final rowSlots = List<int>.filled(length, 0, growable: true);
    var out = 0;
    var next = 0;
    var gone = 0;

    void take(int slot) {
      final row = additions[slot]!;
      rows[out] = row.representative;
      rowSlots[out] = slot;
      out += 1;
      final members = row.members;
      if (members != null) {
        _membersById[row.representative.id] = members;
      } else {
        _membersById.remove(row.representative.id);
      }
    }

    for (var index = 0; index < _rows.length; index += 1) {
      final slot = _rowSlots[index];
      while (next < arriving.length && arriving[next] < slot) {
        take(arriving[next]);
        next += 1;
      }
      if (gone < departing.length && departing[gone] < slot) {
        // Both are ascending, so a removal passed over is a removal for a
        // row that is not in the list: this view no longer describes it.
        assert(false, 'no row at display slot ${departing[gone]}');
        _stale = true;
        return;
      }
      final leaving = gone < departing.length && departing[gone] == slot;
      final replacing = next < arriving.length && arriving[next] == slot;
      if (replacing && !leaving) {
        assert(false, 'two rows at display slot $slot');
        _stale = true;
        return;
      }
      if (leaving) {
        // The old representative's key goes before the new one is written,
        // in case they are the same file.
        _membersById.remove(_rows[index].id);
        gone += 1;
        if (replacing) {
          take(slot);
          next += 1;
        }
        continue;
      }
      rows[out] = _rows[index];
      rowSlots[out] = slot;
      out += 1;
    }
    while (next < arriving.length) {
      take(arriving[next]);
      next += 1;
    }

    if (gone != departing.length || out != length) {
      assert(false, 'merged $out of $length rows, $gone of '
          '${departing.length} removals');
      _stale = true;
      return;
    }
    _rows = rows;
    _rowSlots = rowSlots;
  }

  /// The row a group would have, given one member's membership overridden.
  ///
  /// Mirrors [collapseAssetVersions] deliberately: the position is the first
  /// member in display order, the file shown is the first of the best rank,
  /// and a group of one records no members.
  _GroupRow? _groupRow(
    List<AssetItem> group, {
    required AssetItem flipped,
    required bool flippedMatches,
  }) {
    final matching = <AssetItem>[];
    for (final member in group) {
      final passes = identical(member, flipped)
          ? flippedMatches
          : _member[member.sortSlot] != 0;
      if (passes) matching.add(member);
    }
    if (matching.isEmpty) return null;
    // The index lists a group in catalog order, not display order.
    matching.sort((a, b) => a.sortSlot.compareTo(b.sortSlot));
    var best = matching.first;
    for (final member in matching.skip(1)) {
      if (_representativeRank(member) < _representativeRank(best)) {
        best = member;
      }
    }
    return _GroupRow(
      slot: matching.first.sortSlot,
      representative: best,
      members: matching.length > 1
          ? List<AssetItem>.unmodifiable(matching)
          : null,
    );
  }

}

/// The membership test for one set of filters, as a value.
///
/// This was a closure inside the filter pass. It is a class because the
/// incremental path ([AssetListView.applyChanges]) has to ask of one changed
/// asset exactly what the whole-catalog pass asks of all of them, and two
/// copies of a predicate this long would drift apart. The setup that sat
/// above the closure -- the rig index, and the container an unnamed rig
/// shipped in -- is in [AssetFilterPass.build], which is where its cost
/// stays: once per pass, never per asset.
class AssetFilterPass {
  AssetFilterPass({
    required this.parsed,
    required this.typeFilter,
    required this.rigFilter,
    required this.modelTextureFilter,
    required this.hideIgnored,
    required this.hideZipAssets,
    required this.folderFilter,
    required this.characterRig,
    required this.characterSignature,
    required this.characterContainer,
    required this.rigIndex,
    required this.modelHasValidTextures,
    required this.onNeedsModelKind,
    required this.onNeedsTextureValidation,
  });

  /// Builds the test, including the two things in it that cost a scan.
  factory AssetFilterPass.build({
    required String query,
    required String typeFilter,
    required String rigFilter,
    required String modelTextureFilter,
    required bool hideIgnored,
    required bool hideZipAssets,
    required String? folderFilter,
    required String? characterRig,
    required String? characterSignature,
    required String? characterPath,
    required List<AssetItem> catalog,
    required List<AssetItem> ordered,
    required Map<String, List<String>> rigBonesBySignature,
    required Map<String, bool> modelHasValidTextures,
    required void Function(AssetItem) onNeedsModelKind,
    required void Function(AssetItem) onNeedsTextureValidation,
  }) {
    // Bones beat family names wherever both rigs are known. The index is
    // built once per catalog, not once per pass.
    final rigIndex = rigFilter == 'compatible'
        ? rigIndexFor(catalog, rigBonesBySignature)
        : null;

    // Only an unnamed rig needs this, and finding it is a scan of the
    // catalog, so it is done once per filter pass and only when it can
    // matter -- never per asset, and never for the three named families.
    String? characterContainer;
    if (rigFilter == 'compatible' &&
        rigFamilyByName(characterRig) == RigFamily.other &&
        characterPath != null) {
      final key = normalizePathKey(characterPath);
      for (final asset in ordered) {
        if (normalizePathKey(asset.path) == key) {
          characterContainer = assetContainerKey(asset);
          break;
        }
      }
    }

    return AssetFilterPass(
      parsed: parseAssetQuery(query),
      typeFilter: typeFilter,
      rigFilter: rigFilter,
      modelTextureFilter: modelTextureFilter,
      hideIgnored: hideIgnored,
      hideZipAssets: hideZipAssets,
      folderFilter: folderFilter,
      characterRig: characterRig,
      characterSignature: characterSignature,
      characterContainer: characterContainer,
      rigIndex: rigIndex,
      modelHasValidTextures: modelHasValidTextures,
      onNeedsModelKind: onNeedsModelKind,
      onNeedsTextureValidation: onNeedsTextureValidation,
    );
  }

  final AssetQuery parsed;
  final String typeFilter;
  final String rigFilter;
  final String modelTextureFilter;
  final bool hideIgnored;
  final bool hideZipAssets;
  final String? folderFilter;
  final String? characterRig;
  final String? characterSignature;
  final String? characterContainer;
  final RigIndex? rigIndex;

  /// Live, not a copy: a verdict that lands after this pass was built is
  /// meant to be seen by the next asset the pass is asked about.
  final Map<String, bool> modelHasValidTextures;

  /// The two answers the predicate needs and does not have. Asking is a
  /// subprocess and a parse, so it is queued, not waited for.
  final void Function(AssetItem) onNeedsModelKind;
  final void Function(AssetItem) onNeedsTextureValidation;

  bool matches(AssetItem asset) {
    // A query that cannot be read matches nothing, rather than matching
    // everything: the box says what is wrong with it, and a list that
    // quietly ignored the scoping would be worse than an empty one.
    if (!parsed.isValid) return false;
    if (hideIgnored && asset.ignored) return false;
    if (folderFilter != null &&
        !isUnderFolder(asset.relativePath, folderFilter!)) {
      return false;
    }
    if (hideZipAssets && isZipVirtualPath(asset.path)) return false;
    if (typeFilter == 'character') {
      // Needs the same probe as the animation filter, for the same reason:
      // only a parse can say whether a mesh has bones.
      if (asset.type == 'model' && asset.ext == 'fbx') {
        if (asset.rigFamily == null) {
          onNeedsModelKind(asset);
          return false;
        }
      }
      if (!assetIsCharacterModel(asset)) return false;
    } else if (typeFilter == 'animation') {
      // A parse is still the authority, and is still asked for. But the
      // list no longer waits on it: effectiveType falls back to the folder
      // name, so a rescan that empties modelKind no longer empties this
      // filter. Before this, it showed nothing and queued 34,801 probes.
      if (asset.type == 'model' &&
          asset.ext == 'fbx' &&
          asset.modelKind == null) {
        onNeedsModelKind(asset);
      }
      if (asset.effectiveType != 'animation') return false;
    } else if (typeFilter != 'all' && asset.effectiveType != typeFilter) {
      return false;
    }
    if (!assetPassesRigFilter(
      asset: asset,
      rigFilter: rigFilter,
      characterRig: characterRig,
      characterContainer: characterContainer,
      characterSignature: characterSignature,
      rigIndex: rigIndex,
    )) {
      return false;
    }
    if (asset.type == 'model' && modelTextureFilter != 'all') {
      final hasValid = modelHasValidTextures[asset.id];
      if (hasValid == null) {
        onNeedsTextureValidation(asset);
        return false;
      } else if (modelTextureFilter == 'valid' && !hasValid) {
        return false;
      } else if (modelTextureFilter == 'missing' && hasValid) {
        return false;
      }
    }
    if (parsed.isEmpty) return true;
    return assetMatchesQuery(parsed, asset.queryValue);
  }
}

/// How good a representative this file is for its group: lower is better.
///
/// A drawable format first, because the row that has a picture is the one
/// worth showing: `SK_Chr_BR_War_Robot_01.fbx` rather than one of the six
/// `.uasset` builds of it. Then by extension and path, which is the order
/// [TwinIndex] lists a group in, so the choice does not depend on which
/// sort mode the list happens to be in.
int _representativeRank(AssetItem asset) =>
    previewableModelExts.contains(asset.ext) ? 0 : 1;

/// Collapse the engine-version and format copies of one model into one row.
///
/// `war_robot_01` is in this library seven times: the source FBX and six
/// `.uasset` builds for Unreal 4.19 through 5.1. Searching for it returned
/// seven rows that are all the same model, which is what this answers.
///
/// Grouped by [twinKeyFor] -- same pack, same file name -- so it never
/// reaches across packs: two `pipe_end` files in different kits stay two
/// rows. A file that cannot take part in pairing at all (a texture, a
/// material, a `_Skeleton.uasset`) is its own row, unchanged.
///
/// [ordered] is expected to be in display order and the result keeps it:
/// each group takes the position where it first appeared.
CollapsedAssets collapseAssetVersions(List<AssetItem> ordered) {
  countUiStage('collapse');
  if (ordered.isEmpty) return CollapsedAssets.empty;

  // Insertion-ordered, which is what keeps the result in display order.
  final groups = <String, List<AssetItem>>{};
  final loners = <AssetItem>[];
  // The slot each group takes in the output, so a group's position is where
  // its first member was rather than where the map happens to put it.
  final order = <Object>[];

  for (final asset in ordered) {
    final key = asset.twinKey;
    if (key.isEmpty) {
      loners.add(asset);
      order.add(asset);
      continue;
    }
    final existing = groups[key];
    if (existing == null) {
      groups[key] = <AssetItem>[asset];
      order.add(key);
    } else {
      existing.add(asset);
    }
  }

  final rows = <AssetItem>[];
  final membersById = <String, List<AssetItem>>{};
  for (final slot in order) {
    if (slot is AssetItem) {
      rows.add(slot);
      continue;
    }
    final members = groups[slot as String]!;
    if (members.length == 1) {
      rows.add(members.first);
      continue;
    }
    var best = members.first;
    for (final member in members.skip(1)) {
      if (_representativeRank(member) < _representativeRank(best)) {
        best = member;
      }
    }
    rows.add(best);
    membersById[best.id] = List<AssetItem>.unmodifiable(members);
  }

  return CollapsedAssets(
    rows: List<AssetItem>.unmodifiable(rows),
    membersById: Map<String, List<AssetItem>>.unmodifiable(membersById),
  );
}

/// One model's other copies, in both strengths.
class TwinGroup {
  const TwinGroup({required this.same, required this.possible});

  /// Same product, same name. The same model, as far as a name can say.
  final List<AssetItem> same;

  /// Same name, a product key that does not match, and a name distinctive
  /// enough that the coincidence is unlikely. Shown separately and never
  /// used for a preview.
  final List<AssetItem> possible;

  bool get isEmpty => same.isEmpty && possible.isEmpty;
}

/// Every twin relationship in a catalog, built once per revision.
class TwinIndex {
  TwinIndex._(this._byKey, this._byStem, this._productsByStem);

  factory TwinIndex.of(List<AssetItem> allAssets) {
    final byKey = <String, List<AssetItem>>{};
    final byStem = <String, List<AssetItem>>{};
    final productsByStem = <String, Set<String>>{};
    for (final asset in allAssets) {
      if (!twinEligible(asset)) continue;
      final stem = twinStem(asset.name);
      if (stem.isEmpty) continue;
      final product = twinProductKey(containerDisplayName(asset));
      byKey.putIfAbsent('$product|$stem', () => []).add(asset);
      byStem.putIfAbsent(stem, () => []).add(asset);
      // Only the model side counts towards "one product": the whole point of
      // the weaker tier is a model in one product and its Unreal build in a
      // container named differently, and seven Unreal zips must not look
      // like seven products.
      if (asset.type == 'model') {
        productsByStem.putIfAbsent(stem, () => <String>{}).add(product);
      }
    }
    return TwinIndex._(byKey, byStem, productsByStem);
  }

  final Map<String, List<AssetItem>> _byKey;
  final Map<String, List<AssetItem>> _byStem;
  final Map<String, Set<String>> _productsByStem;

  /// How distinctive a name has to be before a cross-product match is worth
  /// showing. `pipe_end` in a Kenney kit and an unrelated `pipe_end.uasset`
  /// are not the same model.
  static const _minimumPossibleStem = 8;

  /// Every file in one group, keyed the way [twinKeyFor] keys it.
  ///
  /// For [AssetListView], which cannot work out which row stands for a group
  /// without the group's whole membership.
  List<AssetItem> groupFor(String twinKey) =>
      _byKey[twinKey] ?? const <AssetItem>[];

  TwinGroup twinsOf(AssetItem asset) {
    if (!twinEligible(asset)) {
      return const TwinGroup(same: [], possible: []);
    }
    final stem = twinStem(asset.name);
    final product = twinProductKey(containerDisplayName(asset));
    final same = <AssetItem>[];
    for (final other in _byKey['$product|$stem'] ?? const <AssetItem>[]) {
      if (other.id != asset.id) same.add(other);
    }

    final possible = <AssetItem>[];
    final products = _productsByStem[stem] ?? const <String>{};
    final distinctive =
        stem.length >= _minimumPossibleStem && stem.contains('_');
    if (distinctive && products.length <= 1) {
      for (final other in _byStem[stem] ?? const <AssetItem>[]) {
        if (other.id == asset.id) continue;
        if (twinProductKey(containerDisplayName(other)) == product) continue;
        possible.add(other);
      }
    }
    return TwinGroup(
      same: _ordered(same),
      possible: _ordered(possible),
    );
  }

  List<AssetItem> _ordered(List<AssetItem> found) {
    if (found.isEmpty) return const [];
    final sorted = [...found]
      ..sort((a, b) {
        final byExt = a.ext.compareTo(b.ext);
        if (byExt != 0) return byExt;
        return normalizePathKey(a.path).compareTo(normalizePathKey(b.path));
      });
    return List<AssetItem>.unmodifiable(sorted);
  }
}

TwinIndex? _twinIndex;
int? _twinIndexIdentity;

/// The twin index for this catalog, built on first use. Same generation key
/// as the other catalog-wide indexes.
TwinIndex twinIndexFor(List<AssetItem> allAssets) {
  final identity = identityHashCode(allAssets) ^ allAssets.length;
  final known = _twinIndex;
  if (known != null && _twinIndexIdentity == identity) return known;
  countUiStage('twin index build');
  final index = TwinIndex.of(allAssets);
  _twinIndex = index;
  _twinIndexIdentity = identity;
  return index;
}

void resetTwinIndex() {
  _twinIndex = null;
  _twinIndexIdentity = null;
}

/// The twin to draw when the selected file cannot be drawn itself.
///
/// FBX before OBJ on purpose: these packs ship the OBJ in centimetres with
/// nothing in the file to say so, which is the note at the units check in
/// [loadMesh]. Only a "same model" twin -- a guess is not worth a picture.
AssetItem? previewableTwinOf(AssetItem asset, List<AssetItem> allAssets) {
  final twins = twinIndexFor(allAssets).twinsOf(asset);
  for (final ext in const ['fbx', 'obj', 'stl']) {
    for (final other in twins.same) {
      if (other.ext != ext) continue;
      if (previewKindFor(other) != PreviewKind.model) continue;
      return other;
    }
  }
  return null;
}

/// Which clips drive which models, over a whole catalog.
///
/// Built from rig signatures rather than from pairs. Storing the verdict for
/// every pair would be 2,147 characters x 796 clips, about 1.7 million rows,
/// all of which would have to be rewritten the day the rule changed. The
/// facts are the bone names, and rigs repeat hard: 224 clips sampled here
/// hold 12 distinct rigs and 800 characters hold 42. So the answer is
/// computed between *signatures* -- a few hundred pairs for the library --
/// and remembered.
///
/// Built once per catalog revision, never in `build()`.
class RigIndex {
  RigIndex({required this.bonesBySignature});

  /// The bone names behind each signature, from the catalog's `rig_bones`.
  final Map<String, List<String>> bonesBySignature;

  final Map<String, List<AssetItem>> clipsBySignature = {};
  final Map<String, List<AssetItem>> charactersBySignature = {};
  final Map<String, bool> _verdicts = {};

  void add(AssetItem asset) {
    final signature = asset.rigSignature;
    if (signature == null || signature.isEmpty) return;
    if (asset.effectiveType == 'animation') {
      clipsBySignature.putIfAbsent(signature, () => []).add(asset);
    } else if (asset.modelKind == 'mesh') {
      charactersBySignature.putIfAbsent(signature, () => []).add(asset);
    }
  }

  /// Whether a clip on [clipSignature] may drive a character on
  /// [characterSignature]. Unknown bones mean no answer rather than a guess.
  bool? compatible(String? characterSignature, String? clipSignature) {
    if (characterSignature == null ||
        clipSignature == null ||
        characterSignature.isEmpty ||
        clipSignature.isEmpty) {
      return null;
    }
    final key = '$characterSignature|$clipSignature';
    final known = _verdicts[key];
    if (known != null) return known;
    final characterBones = bonesBySignature[characterSignature];
    final clipBones = bonesBySignature[clipSignature];
    if (characterBones == null || clipBones == null) return null;
    final answer = rigMatchNames(characterBones, clipBones);
    _verdicts[key] = answer;
    return answer;
  }

  /// Every clip that can drive [model], nearest first: the model's own
  /// container, then by path so the order cannot depend on the scan.
  List<AssetItem> clipsFor(AssetItem model) =>
      _sorted(model, _matching(model.rigSignature, clipsBySignature, true));

  /// Every rigged mesh [clip] can drive.
  List<AssetItem> modelsFor(AssetItem clip) =>
      _sorted(clip, _matching(clip.rigSignature, charactersBySignature, false));

  List<AssetItem> _matching(
    String? signature,
    Map<String, List<AssetItem>> candidates,
    bool signatureIsCharacter,
  ) {
    if (signature == null || signature.isEmpty) return const [];
    final found = <AssetItem>[];
    for (final entry in candidates.entries) {
      final answer = signatureIsCharacter
          ? compatible(signature, entry.key)
          : compatible(entry.key, signature);
      if (answer == true) found.addAll(entry.value);
    }
    return found;
  }

  List<AssetItem> _sorted(AssetItem anchor, List<AssetItem> found) {
    if (found.isEmpty) return const [];
    final container = assetContainerKey(anchor);
    final sorted = [...found]..sort((a, b) {
      final aHere = assetContainerKey(a) == container ? 0 : 1;
      final bHere = assetContainerKey(b) == container ? 0 : 1;
      if (aHere != bHere) return aHere - bHere;
      return normalizePathKey(a.path).compareTo(normalizePathKey(b.path));
    });
    return List<AssetItem>.unmodifiable(sorted);
  }
}

RigIndex? _rigIndex;
int? _rigIndexIdentity;

/// The index for this catalog, built on first use and kept until the catalog
/// changes. Same generation key as [findNearbyTextures]: a rescan hands out
/// new AssetItem objects, which arrives here as a new identity.
RigIndex rigIndexFor(
  List<AssetItem> allAssets,
  Map<String, List<String>> bonesBySignature,
) {
  final identity =
      identityHashCode(allAssets) ^ allAssets.length ^ bonesBySignature.length;
  final known = _rigIndex;
  if (known != null && _rigIndexIdentity == identity) return known;
  countUiStage('rig index build');
  final index = RigIndex(bonesBySignature: bonesBySignature);
  for (final asset in allAssets) {
    index.add(asset);
  }
  _rigIndex = index;
  _rigIndexIdentity = identity;
  return index;
}

/// Forgets the index. For tests, and for a catalog replaced in place.
void resetRigIndex() {
  _rigIndex = null;
  _rigIndexIdentity = null;
}

/// Whether a clip can drive a model without retargeting between skeletons.
///
/// Two files of the same family share bone names, which is what posing needs.
/// Across families they share none, so no amount of correction helps -- with
/// one exception and one special case.
///
/// The exception is Unreal and Sidekick. The Sidekick rig *is* the Unreal
/// mannequin with attachment and IK bones added, so a Sidekick clip names
/// every bone an Unreal character has. Requiring equal names meant that for
/// the 348 characters stored as `unreal` -- the War Robot among them -- "only
/// animations for my character" passed 0 of 796 clips, because the library
/// holds no `unreal` clips at all: 359 are polygon, 346 sidekick, 91 other.
///
/// The special case is [RigFamily.other]: two rigs nobody has named are the
/// same rig only if they shipped together, so this asks for the container as
/// well. That is a stopgap -- the Dogs pack's mesh and its 88 clips are in one
/// zip, which is the shape of the evidence available before WP5 stores a real
/// bone signature. Without containers to compare, `other` drives nothing.
bool rigFamiliesCompatible(
  RigFamily a,
  RigFamily b, {
  String? containerA,
  String? containerB,
}) {
  if (a == RigFamily.none || b == RigFamily.none) return false;
  if (a == RigFamily.other || b == RigFamily.other) {
    return a == b && containerA != null && containerA == containerB;
  }
  if (a == RigFamily.unreal && b == RigFamily.sidekick) return true;
  if (a == RigFamily.sidekick && b == RigFamily.unreal) return true;
  return a == b;
}

// --- The filter grammar, shared with the MCP -----------------------------
//
// `tag=grungy name=door` scopes each term to one field; a plain word still
// searches name, path and tags together, which is what the box did before and
// is still what most searches are. Spaces mean and, `or` groups the terms
// either side of it, and there are no parentheses -- so `a or b c` is
// (a or b) and c, which is how it reads aloud.
//
// work/atlas_mcp/fixtures/search_queries.json holds the cases this and
// parse_asset_query in atlas_mcp.py are both tested against. The app and the
// MCP have to answer a search identically, so neither side owns the grammar:
// the fixture does, and a case added there fails on whichever side has not
// caught up.

/// The fields a term can name. A plain word gets the internal field 'any',
/// which is deliberately not spellable: `any=dog` is a typo, and saying so is
/// more use than accepting it.
const assetQueryNamedFields = <String>[
  'name',
  'path',
  'tag',
  'type',
  'ext',
  'rig',
];

/// Fields holding one value out of a fixed set, where a substring would
/// mislead: `type=mod` must not quietly mean every model.
const assetQueryExactFields = <String>{'type', 'ext', 'rig'};

/// Recognised only so the refusal can say what it is waiting for. A field
/// that is going to exist deserves a different answer from one that never
/// will, and "unknown field" would send someone looking for a typo.
const assetQueryReservedFields = <String, String>{
  'look':
      'look= is reserved for visual search -- finding assets that look '
      'grungy or gray rather than ones named that. Ask find_similar '
      'instead: ranking by appearance needs a cutoff to become a filter, '
      'and a ranked list is the more useful answer. It reads the vectors '
      'the tagging pass writes (tag_assets.py).',
};

/// What `type=` accepts: [AssetItem.effectiveType], which is the type the
/// list and the dropdown both show.
const assetQueryTypeValues = <String>{
  'model',
  'animation',
  'image',
  'texture',
  'audio',
  'unreal',
  'other',
};

const _assetQueryQuotes = <String>{'"', "'"};

/// One term: a field to look in, and the text to find there.
class AssetQueryTerm {
  const AssetQueryTerm(this.field, this.value);

  /// One of [assetQueryNamedFields], or 'any' for a plain word.
  final String field;

  /// Lowercased, and normalised for the field it belongs to.
  final String value;

  bool matches(String Function(String field) valueOf) {
    final actual = valueOf(field);
    return assetQueryExactFields.contains(field)
        ? actual == value
        : actual.contains(value);
  }

  @override
  bool operator ==(Object other) =>
      other is AssetQueryTerm && other.field == field && other.value == value;

  @override
  int get hashCode => Object.hash(field, value);

  @override
  String toString() => '$field=$value';
}

/// A read query: clauses that all have to hold, each holding the alternatives
/// an `or` collected.
class AssetQuery {
  const AssetQuery(this.clauses) : error = null;

  /// A query that could not be read, carrying what to say about it. The
  /// clauses are empty, so matching on one by mistake lets everything
  /// through rather than nothing -- callers check [isValid] first.
  const AssetQuery.rejected(String message)
    : clauses = const <List<AssetQueryTerm>>[],
      error = message;

  final List<List<AssetQueryTerm>> clauses;

  /// Why the query could not be read, in words to put under the box.
  final String? error;

  bool get isValid => error == null;
  bool get isEmpty => clauses.isEmpty;
}

/// One token of a query: its text, plus which characters came from inside
/// quotes.
///
/// Keeping the origin of every character is the whole point. `"name=dog"` and
/// `name="dog"` produce the same letters and mean different things, and the
/// only thing separating them is where the quotes sat.
class _QueryToken {
  final StringBuffer _text = StringBuffer();
  final StringBuffer _mask = StringBuffer();

  void add(String chunk, {required bool fromQuote}) {
    _text.write(chunk);
    _mask.write((fromQuote ? 'q' : '.') * chunk.length);
  }

  String get body => _text.toString();

  bool get hasQuote => _mask.toString().contains('q');

  /// Where an unquoted `=` splits field from value, or -1 for none. Only the
  /// first one splits, so `name=a=b` searches names for `a=b`.
  int get unquotedEquals {
    final text = body;
    final mask = _mask.toString();
    for (var index = 0; index < text.length; index += 1) {
      if (text[index] == '=' && mask[index] == '.') return index;
    }
    return -1;
  }
}

bool _isQuerySpace(String character) => character.trim().isEmpty;

/// Split a query into tokens, keeping quoted runs whole.
List<_QueryToken> _scanAssetQuery(String text) {
  final tokens = <_QueryToken>[];
  var index = 0;
  while (index < text.length) {
    if (_isQuerySpace(text[index])) {
      index += 1;
      continue;
    }
    final token = _QueryToken();
    while (index < text.length && !_isQuerySpace(text[index])) {
      final quote = text[index];
      if (_assetQueryQuotes.contains(quote)) {
        index += 1;
        final start = index;
        while (index < text.length && text[index] != quote) {
          index += 1;
        }
        if (index >= text.length) {
          throw const FormatException(
            'Unclosed quote in the search. Close it, or drop both quotes.',
          );
        }
        token.add(text.substring(start, index), fromQuote: true);
        index += 1;
      } else {
        final start = index;
        while (index < text.length &&
            !_isQuerySpace(text[index]) &&
            !_assetQueryQuotes.contains(text[index])) {
          index += 1;
        }
        token.add(text.substring(start, index), fromQuote: false);
      }
    }
    tokens.add(token);
  }
  return tokens;
}

/// One normalised term, or a [FormatException] saying why not.
AssetQueryTerm _assetQueryTerm(String? rawField, String rawValue) {
  var field = 'any';
  if (rawField != null) {
    field = rawField.trim().toLowerCase();
    if (field.isEmpty) {
      throw const FormatException(
        'A search term cannot start with `=`. Write field=value, or a plain '
        'word to search everything.',
      );
    }
    final reserved = assetQueryReservedFields[field];
    if (reserved != null) throw FormatException(reserved);
    if (!assetQueryNamedFields.contains(field)) {
      throw FormatException(
        "Unknown search field '$field'. Use one of: "
        "${assetQueryNamedFields.join(', ')} -- or a plain word, which "
        'searches name, path and tags together.',
      );
    }
  }

  var value = rawValue.trim().toLowerCase();
  if (field == 'ext') {
    value = value.replaceFirst(RegExp(r'^\.+'), '');
  } else if (field == 'path') {
    // A path typed with Windows separators has to find the forward slashes
    // the catalog stores.
    value = value.replaceAll('\\', '/');
  }
  if (value.isEmpty) {
    throw FormatException(
      '$field= has no value, so it would match everything. Give it one, or '
      'remove it.',
    );
  }
  if (field == 'type' && !assetQueryTypeValues.contains(value)) {
    throw FormatException(
      "Unknown type '$value' in type=. Use one of: "
      "${assetQueryTypeValues.join(', ')}.",
    );
  }
  return AssetQueryTerm(field, value);
}

/// Read a filter box into something that can be matched.
///
/// Mirrors parse_asset_query in atlas_mcp.py, including the wording of every
/// refusal. An empty query is no constraint, which is a reasonable thing to
/// ask for and not an error.
AssetQuery parseAssetQuery(String text) {
  final List<_QueryToken> tokens;
  try {
    tokens = _scanAssetQuery(text);
  } on FormatException catch (error) {
    return AssetQuery.rejected(error.message);
  }

  const danglingOr = AssetQuery.rejected(
    '`or` needs a search term either side of it.',
  );
  final clauses = <List<AssetQueryTerm>>[];
  var pendingOr = false;

  for (final token in tokens) {
    final body = token.body;
    final split = token.unquotedEquals;
    final word = body.trim().toLowerCase();

    // `and` is a noise word, kept for people who type what they mean.
    // Quoting escapes both, so "or" stays a searchable term.
    if (split < 0 && !token.hasQuote && (word == 'and' || word == 'or')) {
      if (pendingOr || (word == 'or' && clauses.isEmpty)) return danglingOr;
      pendingOr = word == 'or';
      continue;
    }

    final AssetQueryTerm term;
    try {
      term = _assetQueryTerm(
        split < 0 ? null : body.substring(0, split),
        split < 0 ? body : body.substring(split + 1),
      );
    } on FormatException catch (error) {
      return AssetQuery.rejected(error.message);
    }

    if (pendingOr) {
      clauses.last.add(term);
      pendingOr = false;
    } else {
      clauses.add(<AssetQueryTerm>[term]);
    }
  }

  if (pendingOr) return danglingOr;
  return AssetQuery(clauses);
}

/// Whether an asset passes a parsed query.
///
/// Mirrors query_matches in atlas_mcp.py. [valueOf] hands back the text for
/// one field, so this stays a function of the grammar rather than of
/// [AssetItem] -- which is what makes it testable against the fixture.
bool assetMatchesQuery(
  AssetQuery query,
  String Function(String field) valueOf,
) {
  for (final clause in query.clauses) {
    var passed = false;
    for (final term in clause) {
      if (term.matches(valueOf)) {
        passed = true;
        break;
      }
    }
    if (!passed) return false;
  }
  return true;
}

/// A directory named for animation, for a file nothing has probed yet.
///
/// Mirrors looks_like_animation in atlas_mcp.py, and is a guess: the probe
/// outranks it wherever there is a probed answer. Measured against the probe
/// on 100 sampled FBX -- 98% precision, 100% recall, the single miss being
/// the reference character mesh that ships inside the animation pack.
///
/// Built from what is in the library rather than guessed. Every FBX path
/// containing "anim" comes to two real directories, `Animations` (784 files)
/// and `ANIMATION_Base_Locomotion_SourceFiles_v3.zip!` (721), against
/// filenames like `SM_Prop_Hunting_Animal_Head_01.fbx`. Hence both halves:
/// only directories are read, because every false positive in the library is
/// a filename; and `anim`/`anims` must be the whole segment while
/// `animation` may be a prefix, or `Props/Animal_Pen.fbx` reads as a clip.
final _animationSegment = RegExp(r'^(anims?$|animation)', caseSensitive: false);

/// Collision hulls ship beside the clips they belong to, and a hull is a mesh
/// however it is filed.
final _notAnimationSegment = RegExp(
  r'^(collision|collider)',
  caseSensitive: false,
);

bool looksLikeAnimation(String relativePath) {
  final parts = relativePath.replaceAll('\\', '/').split('/');
  // Drop the filename: the directories are the evidence.
  final folders = parts.length > 1 ? parts.sublist(0, parts.length - 1)
      : const <String>[];
  for (final folder in folders) {
    if (_notAnimationSegment.hasMatch(folder)) return false;
  }
  return folders.any(_animationSegment.hasMatch);
}

/// Model formats the preview can import and therefore introspect.
///
/// OBJ is here because the parser now keeps `vt` and `usemtl`; before that it
/// produced geometry with no texture information, so there was nothing for the
/// discovery panel to say about one.
/// The model formats Atlas can draw.
///
/// GLB and glTF read through cgltf in the same importer. DAE is not here on
/// purpose: all 3,045 of them have a same-name FBX or OBJ in their own pack,
/// so a COLLADA reader would add no model that cannot already be seen.
const previewableModelExts = {'fbx', 'obj', 'stl', 'glb', 'gltf'};

/// The model formats that can be read from inside an archive.
///
/// A `.gltf` keeps its geometry in a separate `.bin` beside it. An entry in
/// a zip arrives as bytes with no folder to look in, so a loose `.gltf` on
/// disk reads and one inside an archive does not -- it falls back to its
/// twin, which every glTF in this library has.
const inArchiveModelExts = {'fbx', 'obj', 'stl', 'glb'};

/// One material, with its resolved texture shown rather than described.
///
/// "Is this model textured?" is a question a swatch answers instantly, and a
/// list of paths does not: a model can resolve its atlas correctly and still
/// look grey, because that is the part of the atlas it uses.
/// How long after the last keystroke a typing-driven filter waits.
///
/// Measured on the 480,826-asset catalog by
/// `test/select_and_switch_cost_test.dart` on 2026-11-29: a filter pass
/// carrying a query costs 485 ms and the collapse after it 198 ms with its
/// keys warm, 681 ms cold -- all of it on the UI thread. At the old 120 ms
/// an ordinary gap between two keystrokes was enough to start a pass, so a
/// typed word queued several, and each one blocked the keystrokes behind
/// it. This window is longer than the gaps inside typing and shorter than
/// the pass it holds back.
const typingPauseMs = 400;

/// Runs work once typing stops.
///
/// Unlike [ListRefreshCoalescer], which fires a fixed window after the
/// *first* request in a burst, this restarts its timer on every keystroke:
/// what decides is the gap after the last one.
class TypingDebouncer {
  TypingDebouncer({this.window = const Duration(milliseconds: typingPauseMs)});

  final Duration window;
  Timer? _pending;

  /// Replaces any pending action with this one, [window] from now.
  void run(void Function() action) {
    _pending?.cancel();
    _pending = Timer(window, () {
      _pending = null;
      action();
    });
  }

  /// For the keystroke that cannot wait -- emptying the box, where the
  /// result is already known and waiting only looks broken.
  void runNow(void Function() action) {
    cancel();
    action();
  }

  bool get hasPending => _pending != null;

  void cancel() {
    _pending?.cancel();
    _pending = null;
  }
}

/// How long a sweep of background verdicts may hold back a list refresh.
///
/// Longer than a refresh costs (two filter passes and two collapses over the
/// whole catalog, about 1.3 s on this library) so a sweep of tens of
/// thousands of files cannot spend more of the thread on redrawing the list
/// than on the work itself.
const listRefreshWindowMs = 1500;

/// Collects list invalidations that arrive in a burst into one.
///
/// The texture filter validates models lazily: the filter pass queues every
/// model it has no verdict for, and each verdict changes what the list shows.
/// Applying them one at a time meant a whole-catalog refresh per file --
/// 48,000 of them, each about 1.3 s, on the UI thread. The window burned a
/// core for 46 minutes doing that, and a model load waiting behind it took
/// 13 minutes 57 seconds.
///
/// The verdicts themselves are never delayed or dropped; only the redraw is.
class ListRefreshCoalescer {
  ListRefreshCoalescer({
    required this.onRefresh,
    this.window = const Duration(milliseconds: listRefreshWindowMs),
  });

  final VoidCallback onRefresh;
  final Duration window;
  Timer? _pending;

  /// Refreshes once, [window] from the first request in a burst.
  void request() {
    if (_pending != null) return;
    _pending = Timer(window, () {
      _pending = null;
      onRefresh();
    });
  }

  bool get hasPending => _pending != null;

  void cancel() {
    _pending?.cancel();
    _pending = null;
  }
}

/// What the embedding store already holds, for the tagging strip.
class TaggedCounts {
  const TaggedCounts({required this.models, required this.textures});

  /// Vectors made from a render of a model, and from a texture image.
  final int models;
  final int textures;

  bool get any => models + textures > 0;
}

/// Counts the vectors beside the catalog, by what they were made from.
///
/// One read of one index table, not a tagging run: starting the embedder to
/// answer this would load 325 MB of model to print a number.
///
/// The strip used to say "visual tagging has not been started" whenever no
/// run had happened *in this process*, which is every ordinary launch. It
/// said that over a store holding 138,747 vectors, and was believed. Atlas
/// still never writes here -- `tagging.py` owns the store, DECISIONS.md
/// EMB-001 -- and deliberately does not recompute what counts as outstanding:
/// that lives in one place, in Python, and this reports only what is there.
Future<TaggedCounts?> readTaggedCounts(String? catalogDirectory) async {
  if (catalogDirectory == null) return null;
  final path =
      '$catalogDirectory${Platform.pathSeparator}embeddings_index.sqlite';
  if (!File(path).existsSync()) return null;
  Database? database;
  try {
    database = await databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    final rows = await database.rawQuery(
      'select source, count(*) as tally from embedding_index group by source',
    );
    var models = 0;
    var textures = 0;
    for (final row in rows) {
      final count = (row['tally'] as int?) ?? 0;
      if (row['source'] == 'image') {
        textures += count;
      } else {
        models += count;
      }
    }
    return TaggedCounts(models: models, textures: textures);
  } catch (error) {
    // A missing table, a store from a newer writer, no ffi factory in a test:
    // none of them are worth a dialog. The strip falls back to its own state.
    fbxLog('Could not read the embedding index: $error');
    return null;
  } finally {
    await database?.close();
  }
}

/// The tagging strip: one line, and only when there is something to say.
///
/// Visual tagging runs for hours and is meant to be forgotten about, so this
/// is deliberately small and deliberately silent when idle. It appears when
/// a run starts, and when something is wrong that the person can act on.
class VisualTaggingStrip extends StatelessWidget {
  const VisualTaggingStrip({
    required this.progress,
    required this.unavailable,
    required this.onPause,
    required this.onResume,
    required this.onStop,
    required this.onStart,
    this.mode = TaggingMode.balanced,
    this.onModeChanged,
    this.tagged,
    super.key,
  });

  final TagProgress progress;

  /// How hard a run may push the machine, and how to change it.
  final TaggingMode mode;
  final ValueChanged<TaggingMode>? onModeChanged;

  /// Why tagging cannot run -- no Python, no script -- or null.
  final String? unavailable;

  /// What the store holds from earlier runs, or null if it could not be read.
  final TaggedCounts? tagged;

  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onStop;
  final VoidCallback onStart;

  /// What the strip says when no run is going.
  ///
  /// "Not started" is only true of this process, and saying it over a full
  /// store reads as "none of your library is tagged", which was wrong by
  /// 138,747 vectors.
  String get idleMessage {
    final counts = tagged;
    if (counts == null || !counts.any) {
      return 'Visual tagging has not been started. It renders each model '
          'and learns what it looks like, in the background.';
    }
    return '${counts.models} models and ${counts.textures} textures are '
        'tagged. Start again to pick up anything added since.';
  }

  /// The four modes, as a menu rather than a row of buttons.
  ///
  /// A changed mode takes effect on the next run: the worker is started
  /// with its thread count and restarting it mid-batch would throw away
  /// renders already paid for.
  Widget _modePicker() {
    final change = onModeChanged;
    if (change == null) return const SizedBox.shrink();
    return PopupMenuButton<TaggingMode>(
      tooltip: 'How hard tagging may push this machine',
      initialValue: mode,
      onSelected: change,
      itemBuilder: (context) => [
        for (final candidate in TaggingMode.values)
          PopupMenuItem<TaggingMode>(
            value: candidate,
            child: Text(
              '${candidate.label} - ${candidate.describe}',
              style: const TextStyle(fontSize: 12),
            ),
          ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              mode.label,
              style: const TextStyle(fontSize: 11, color: Color(0xff55606e)),
            ),
            const Icon(Icons.arrow_drop_down, size: 16),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final problem = unavailable;
    if (problem != null) {
      return _bar(
        background: const Color(0xfffff4e0),
        border: const Color(0xffe0c080),
        child: Row(
          children: [
            const Icon(Icons.info_outline, size: 15),
            const SizedBox(width: 8),
            Expanded(
              child: Text(problem, style: const TextStyle(fontSize: 11)),
            ),
          ],
        ),
      );
    }

    // Idle still shows a row, because the button to leave idle lives in it.
    // Returning an empty box here made the only way to start visual tagging
    // unreachable: the strip appeared once a run was going, which is after
    // the point at which anyone needed it.
    if (progress.state == TagState.idle) {
      return _bar(
        background: const Color(0xfff7f8fa),
        border: const Color(0xffdfe3ea),
        child: Row(
          children: [
            const Icon(Icons.auto_awesome, size: 14, color: Color(0xff6b7a8d)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                idleMessage,
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xff55606e),
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            _modePicker(),
            TextButton(
              onPressed: onStart,
              child: const Text(
                'Start visual tagging',
                style: TextStyle(fontSize: 11),
              ),
            ),
          ],
        ),
      );
    }

    final fraction = progress.fraction;
    return _bar(
      background: const Color(0xfff2f6fb),
      border: const Color(0xffc8d6e5),
      child: Row(
        children: [
          SizedBox(
            width: 120,
            child: LinearProgressIndicator(
              value: progress.isBusy ? fraction : (fraction ?? 0),
              minHeight: 4,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              progress.summary,
              style: const TextStyle(fontSize: 11),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (progress.assetsPerMinute > 0)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                '${progress.assetsPerMinute.toStringAsFixed(0)}/min',
                style: const TextStyle(fontSize: 11, color: Color(0xff55606e)),
              ),
            ),
          // Which stage the run is waiting in. The two totals are what say
          // whether more lanes would help, and the answer has been guessed
          // wrong here five times out of six.
          if (progress.renderWaitMs + progress.workerWaitMs > 0)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Tooltip(
                message:
                    'Time the lanes spent waiting: '
                    '${(progress.renderWaitMs / 1000).toStringAsFixed(0)}s '
                    'rendering, '
                    '${(progress.workerWaitMs / 1000).toStringAsFixed(0)}s '
                    'embedding. The larger one is the limit.',
                child: Text(
                  progress.renderWaitMs >= progress.workerWaitMs
                      ? 'render-bound'
                      : 'embed-bound',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xff55606e),
                  ),
                ),
              ),
            ),
          _modePicker(),
          if (progress.failed > 0 || progress.givenUp > 0)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                [
                  if (progress.failed > 0) '${progress.failed} failed',
                  if (progress.givenUp > 0) '${progress.givenUp} skipped',
                ].join(', '),
                style: const TextStyle(fontSize: 11, color: Color(0xff8a6d3b)),
              ),
            ),
          // Two IconButtons rather than ToggleButtons: a Tooltip placed as a
          // direct child of ToggleButtons corrupts the Windows accessibility
          // tree and the app hard-crashes inside flutter_windows.dll on the
          // next window resize.
          if (progress.state == TagState.running)
            IconButton(
              tooltip: 'Pause visual tagging',
              icon: const Icon(Icons.pause, size: 16),
              onPressed: onPause,
            ),
          if (progress.state == TagState.paused && progress.remaining > 0)
            IconButton(
              tooltip: 'Resume visual tagging',
              icon: const Icon(Icons.play_arrow, size: 16),
              onPressed: onResume,
            ),
          if (progress.isBusy)
            IconButton(
              tooltip: 'Stop after the current batch',
              icon: const Icon(Icons.stop, size: 16),
              onPressed: onStop,
            ),
          if (!progress.isBusy && progress.state != TagState.finished)
            IconButton(
              tooltip: 'Start visual tagging',
              icon: const Icon(Icons.auto_awesome, size: 16),
              onPressed: onStart,
            ),
        ],
      ),
    );
  }

  Widget _bar({
    required Color background,
    required Color border,
    required Widget child,
  }) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    decoration: BoxDecoration(
      color: background,
      border: Border(top: BorderSide(color: border)),
    ),
    child: child,
  );
}

/// The one-line status under a material's swatch.
///
/// "flat colour" and "asked for a texture and did not get one" look identical
/// on screen but mean opposite things: the first is how a collision hull is
/// supposed to look, the second is a broken link worth chasing.
String materialSummaryLine(
  MeshMaterial material, {
  int? width,
  int? height,
  TextureSource inferred = TextureSource.none,
}) {
  final extras = <String>[
    if (material.hasNormalMap) 'normal map',
    if (material.hasEmissiveMap) 'emissive map',
  ];
  final suffix = extras.isEmpty ? '' : ', ${extras.join(', ')}';

  if (width != null && height != null) {
    final embedded = material.hasEmbeddedTexture ? ' (embedded)' : '';
    final source = inferred == TextureSource.none
        ? ''
        : ' (${inferred.label})';
    return 'textured ${width}x$height$embedded$source$suffix';
  }
  if (material.texturesMissing) {
    final count = material.textures.length;
    final noun = count == 1 ? 'texture' : 'textures';
    return 'missing: asks for $count $noun, none found$suffix';
  }
  return 'flat colour, no texture$suffix';
}

/// The hand-picked value that means "draw this one flat".
///
/// A path nothing can resolve, chosen so it survives being stored beside
/// real paths in the same setting.
const noTextureChoice = 'none:flat-colour';

/// Picks a texture for a model by hand, from what was scanned beside it.
///
/// Automatic resolution covers the models that say what they want. This covers
/// the ones that do not: an OBJ with no `mtllib`, or a model whose pack is
/// missing. The candidates are the same nearby textures the discovery panel
/// lists, so the answer is already on screen -- this applies one.
class TexturePickerButton extends StatelessWidget {
  const TexturePickerButton({
    required this.candidates,
    required this.chosenPath,
    required this.onChosen,
    this.inferred = TextureSource.none,
    this.inferredName,
    super.key,
  });

  final List<AssetItem> candidates;
  final String? chosenPath;

  /// Null clears the choice and goes back to whatever resolved on its own.
  final ValueChanged<String?> onChosen;

  /// Which tier answered, when the texture on screen was inferred rather
  /// than named by the file. Said out loud: a guess and an authored answer
  /// look identical once applied, and only one of them is evidence.
  final TextureSource inferred;

  /// The inferred texture's file name, for the same line.
  final String? inferredName;

  @override
  Widget build(BuildContext context) {
    if (candidates.isEmpty) return const SizedBox.shrink();
    final chosen = chosenPath;
    final chosenName = chosen == null
        ? null
        : candidates
              .where((asset) => asset.path == chosen)
              .map((asset) => asset.name)
              .firstOrNull;

    return Container(
      constraints: const BoxConstraints(maxWidth: 260),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: .9),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.black12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              chosenName != null
                  ? 'Texture: $chosenName'
                  : inferred == TextureSource.none
                  ? 'Texture: auto'
                  : 'Texture: ${inferred.label}'
                        '${inferredName == null ? '' : ' - $inferredName'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: chosenName == null ? Colors.black54 : Colors.black87,
              ),
            ),
          ),
          PopupMenuButton<String?>(
            tooltip: 'Apply a scanned texture to this model',
            icon: const Icon(Icons.texture, size: 18),
            onSelected: onChosen,
            itemBuilder: (context) => [
              const PopupMenuItem<String?>(
                value: null,
                child: Text('Auto (whatever the model asks for)'),
              ),
              // So a wrong inference can be turned off for one model
              // without turning the feature off for the library.
              const PopupMenuItem<String?>(
                value: noTextureChoice,
                child: Text('None (flat colour)'),
              ),
              const PopupMenuDivider(),
              for (final asset in candidates.take(40))
                PopupMenuItem<String?>(
                  value: asset.path,
                  child: Text(
                    asset.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Makes this model the one animation clips are played on.
///
/// Only offered for a model that actually carries skin weights: a prop has
/// nothing for a clip to move, and offering it would just fail later.
class AnimationCharacterButton extends StatelessWidget {
  const AnimationCharacterButton({
    required this.isChosen,
    required this.onPressed,
    super.key,
  });

  final bool isChosen;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return FilledButton.tonalIcon(
      onPressed: onPressed,
      icon: Icon(isChosen ? Icons.person : Icons.person_outline, size: 18),
      label: Text(isChosen ? 'Animation character' : 'Use for animations'),
    );
  }
}

/// Shows a model once per material, side by side.
///
/// Two quite different problems have the same answer. A pack may give one
/// model several interchangeable looks, and you want to see them together
/// rather than cycling. And some files stack every variant of a character on
/// the same geometry -- `SimplePeople3.fbx` holds twelve, differing only by
/// material -- which drawn together fight for identical pixels at identical
/// depth and read as a mess of z-fighting. Drawn one per cell they are twelve
/// characters.
/// What a grid cell stands for.
///
/// Two different questions wear the same shape. "What does this model look
/// like in each of its palettes" is about textures and is the common one;
/// "what is actually stacked in this file" is about materials, and only
/// matters for the files that hide a dozen characters in one mesh.
enum VariantGridMode { texture, material, object }

/// Shows a model once per texture, side by side.
///
/// The materials are left alone and each cell puts one atlas on all of them,
/// exactly as picking that texture by hand would. For the models this is for
/// -- a Synty character with one material and four palettes -- that is the
/// whole story; for a multi-material model it flattens the materials
/// together, which is a fair price for seeing the palettes at all.
class TextureVariantGrid extends StatefulWidget {
  const TextureVariantGrid({
    required this.mesh,
    required this.variants,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.renderMode,
    required this.lightingMode,
    required this.cullBackFaces,
    required this.interacting,
    this.uvSetOverride,
    super.key,
  });

  final MeshModel mesh;
  final List<AssetItem> variants;
  final double yaw;
  final double pitch;
  final double zoom;
  final RenderMode renderMode;
  final LightingMode lightingMode;
  final bool cullBackFaces;
  final bool interacting;
  final String? uvSetOverride;

  @override
  State<TextureVariantGrid> createState() => _TextureVariantGridState();
}

class _TextureVariantGridState extends State<TextureVariantGrid> {
  late Future<List<MeshModel?>> _meshes;

  @override
  void initState() {
    super.initState();
    _meshes = _applyAll();
  }

  @override
  void didUpdateWidget(covariant TextureVariantGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Only the mesh and the list matter. Rebuilding these on a camera drag
    // would decode every image again, once per frame.
    if (!identical(oldWidget.mesh, widget.mesh) ||
        !_sameVariants(oldWidget.variants, widget.variants)) {
      _meshes = _applyAll();
    }
  }

  bool _sameVariants(List<AssetItem> a, List<AssetItem> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i += 1) {
      if (a[i].path != b[i].path) return false;
    }
    return true;
  }

  Future<List<MeshModel?>> _applyAll() async {
    final built = <MeshModel?>[];
    for (final variant in widget.variants) {
      try {
        built.add(await applyChosenTexture(widget.mesh, variant.path));
      } catch (error) {
        // A format Flutter and the image package both refuse is a cell that
        // says so, not a grid that fails.
        fbxLog('Variant texture ${variant.name} could not be read: $error');
        built.add(null);
      }
    }
    return built;
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<List<MeshModel?>>(
      future: _meshes,
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final meshes = snapshot.data!;
        return PagedGrid(
          itemCount: meshes.length,
          itemBuilder: (context, index) {
            final variant = widget.variants[index];
            final mesh = meshes[index];
            return VariantGridCell(
              label: variant.name,
              child: mesh == null
                  ? const Center(
                      child: Text(
                        'Could not read this image.',
                        style: TextStyle(color: Colors.black54, fontSize: 11),
                      ),
                    )
                  : RasterModelView(
                      mesh: mesh,
                      yaw: widget.yaw,
                      pitch: widget.pitch,
                      zoom: widget.zoom,
                      renderMode: widget.renderMode,
                      lightingMode: widget.lightingMode,
                      cullBackFaces: widget.cullBackFaces,
                      useBaseTexture: true,
                      useNormalMaps: true,
                      useEmissiveMaps: true,
                      useSpecular: true,
                      interacting: widget.interacting,
                      uvSetOverride: widget.uvSetOverride,
                    ),
            );
          },
        );
      },
    );
  }
}

/// One framed, captioned cell of either grid.
class VariantGridCell extends StatelessWidget {
  const VariantGridCell({
    required this.label,
    required this.child,
    super.key,
  });

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: Colors.black12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        children: [
          Expanded(child: child),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}

/// One cell of a [CellVariantGrid]: a label and which slice of the mesh to
/// draw.
class VariantCell {
  const VariantCell({
    required this.label,
    this.material = -1,
    this.object = -1,
  });

  final String label;
  final int material;
  final int object;
}

/// How many cells a page holds. Three by three keeps each cell large enough
/// to read a face on.
const variantCellsPerPage = 9;

/// A grid that turns pages instead of scrolling.
///
/// The viewport's wheel is the zoom, and a scrolling grid took the same
/// wheel: one notch both zoomed every cell and slid the grid, which is the
/// worst of both. Pages leave the wheel to the camera, and a page is built
/// from rows of expanded cells rather than a scroll view so there is nothing
/// for the wheel to move.
class PagedGrid extends StatefulWidget {
  const PagedGrid({
    required this.itemCount,
    required this.itemBuilder,
    super.key,
  });

  final int itemCount;
  final Widget Function(BuildContext context, int index) itemBuilder;

  @override
  State<PagedGrid> createState() => _PagedGridState();
}

class _PagedGridState extends State<PagedGrid> {
  int page = 0;

  @override
  Widget build(BuildContext context) {
    final pages = math.max(1, (widget.itemCount / variantCellsPerPage).ceil());
    if (page >= pages) page = pages - 1;
    final start = page * variantCellsPerPage;
    final end = math.min(widget.itemCount, start + variantCellsPerPage);
    final onPage = end - start;
    final columns = math.max(1, math.sqrt(onPage).ceil());
    final rows = math.max(1, (onPage / columns).ceil());

    return Column(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Column(
              children: [
                for (var row = 0; row < rows; row += 1)
                  Expanded(
                    child: Row(
                      children: [
                        for (var column = 0; column < columns; column += 1)
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: start + row * columns + column < end
                                  ? widget.itemBuilder(
                                      context,
                                      start + row * columns + column,
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (pages > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: 'Previous page',
                  icon: const Icon(Icons.chevron_left),
                  onPressed: page > 0 ? () => setState(() => page -= 1) : null,
                ),
                Text('Page ${page + 1} of $pages'),
                IconButton(
                  tooltip: 'Next page',
                  icon: const Icon(Icons.chevron_right),
                  onPressed: page + 1 < pages
                      ? () => setState(() => page += 1)
                      : null,
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Shows a model once per slice, side by side.
///
/// A slice is a material or a node of the file. Both exist for the same
/// reason: some files are several complete models standing in one place --
/// `SimplePeople3.fbx` holds twelve, one per material; `Characters.fbx` in
/// Dungeon Realms holds eleven, one per node -- which drawn together fight
/// for identical pixels at identical depth and read as a mess of z-fighting.
/// Drawn one per cell they are twelve characters.
class CellVariantGrid extends StatelessWidget {
  const CellVariantGrid({
    required this.mesh,
    required this.cells,
    required this.yaw,
    required this.pitch,
    required this.zoom,
    required this.renderMode,
    required this.lightingMode,
    required this.cullBackFaces,
    required this.interacting,
    this.uvSetOverride,
    super.key,
  });

  final MeshModel mesh;
  final List<VariantCell> cells;
  final double yaw;
  final double pitch;
  final double zoom;
  final RenderMode renderMode;
  final LightingMode lightingMode;
  final bool cullBackFaces;
  final bool interacting;
  final String? uvSetOverride;

  /// One cell per material.
  static List<VariantCell> byMaterial(MeshModel mesh) => [
    for (var i = 0; i < mesh.materials.length; i += 1)
      VariantCell(
        label: mesh.materials[i].name.isEmpty
            ? 'Material $i'
            : mesh.materials[i].name,
        material: i,
      ),
  ];

  /// One cell per node of the file.
  static List<VariantCell> byObject(MeshModel mesh) => [
    for (var i = 0; i < mesh.objectNames.length; i += 1)
      VariantCell(
        label: mesh.objectNames[i].isEmpty ? 'Object $i' : mesh.objectNames[i],
        object: i,
      ),
  ];

  @override
  Widget build(BuildContext context) {
    if (cells.length <= 1) {
      return const Center(
        child: Text(
          'There is only one of these, so there is nothing to compare.',
          style: TextStyle(color: Colors.black54),
        ),
      );
    }
    return PagedGrid(
      itemCount: cells.length,
      itemBuilder: (context, index) {
        final cell = cells[index];
        return VariantGridCell(
          label: cell.label,
          child: RasterModelView(
            mesh: mesh,
            yaw: yaw,
            pitch: pitch,
            zoom: zoom,
            renderMode: renderMode,
            lightingMode: lightingMode,
            cullBackFaces: cullBackFaces,
            useBaseTexture: true,
            useNormalMaps: true,
            useEmissiveMaps: true,
            useSpecular: true,
            interacting: interacting,
            uvSetOverride: uvSetOverride,
            visibleMaterial: cell.material,
            visibleObject: cell.object,
          ),
        );
      },
    );
  }
}

/// An attachment's file name with the boilerplate taken off.
///
/// `SM_Chr_Attach_Dwarf_Beard_04.fbx` becomes `Dwarf Beard 04`. Purely for the
/// chip label: every pack prefixes the same four tokens, so leaving them on
/// means every chip starts with the same eleven characters and the part that
/// tells them apart is the part that gets ellipsised away.
String attachmentDisplayName(String fileName) {
  const boilerplate = {'sm', 'sk', 'chr', 'attach', 'fbx', 'obj'};
  final words = fileName
      .replaceFirst(RegExp(r'\\.[^.]+$'), '')
      .split(RegExp(r'[^A-Za-z0-9]+'))
      .where((word) => word.isNotEmpty && !boilerplate.contains(word.toLowerCase()));
  return words.isEmpty ? fileName : words.join(' ');
}

/// Which variant of each interchangeable part a modular kit is wearing.
///
/// A kit ships every option in the one file, each at the joint it hangs from:
/// the Polygon mech has eight heads, ten shoulder plates and twelve chest
/// weapons per side, 215 nodes in all. Drawn together they interpenetrate,
/// which is the difference between looking at a mech and looking at every
/// mech at once. One variant per slot is the default; the rest are a click.
class SlotPickerPanel extends StatelessWidget {
  const SlotPickerPanel({
    required this.slots,
    required this.objectNames,
    required this.choice,
    required this.applied,
    required this.onChoose,
    required this.onApplied,
    required this.onReset,
    super.key,
  });

  final List<ObjectSlot> slots;
  final List<String> objectNames;

  /// Which variant each slot shows, by [ObjectSlot.key]; absent means the
  /// first, and [slotChoiceNone] means the slot is empty.
  final Map<String, int> choice;

  /// False while the whole file is drawn at once, which disables the picks.
  final bool applied;
  final void Function(String key, int index) onChoose;
  final ValueChanged<bool> onApplied;
  final VoidCallback onReset;

  String _nameOf(int object) =>
      object >= 0 && object < objectNames.length ? objectNames[object] : '';

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxHeight: 260),
      decoration: const BoxDecoration(
        color: Color(0xfffafbfe),
        border: Border(bottom: BorderSide(color: Colors.black12)),
      ),
      child: SingleChildScrollView(
        key: const PageStorageKey('slot-picker-panel'),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'A modular kit: every option ships in the one file, at the '
                    'joint it hangs from. One of each is drawn -- pick another, '
                    'or leave a slot empty.',
                    style: TextStyle(color: Colors.black54, fontSize: 11),
                  ),
                ),
                TextButton(onPressed: onReset, child: const Text('Reset')),
                const Text(
                  'Draw every variant',
                  style: TextStyle(fontSize: 11),
                ),
                Switch(
                  value: !applied,
                  onChanged: (next) => onApplied(!next),
                ),
              ],
            ),
            for (final slot in slots)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 150,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          slotDisplayName(slot.key),
                          style: const TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 11,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: [
                          for (var i = 0; i < slot.objects.length; i += 1)
                            ChoiceChip(
                              visualDensity: VisualDensity.compact,
                              label: Text(
                                slotVariantLabel(
                                  key: slot.key,
                                  objectName: _nameOf(slot.objects[i]),
                                ),
                                style: const TextStyle(fontSize: 10),
                              ),
                              selected:
                                  applied && (choice[slot.key] ?? 0) == i,
                              onSelected: applied
                                  ? (_) => onChoose(slot.key, i)
                                  : null,
                            ),
                          ChoiceChip(
                            visualDensity: VisualDensity.compact,
                            label: const Text(
                              'none',
                              style: TextStyle(fontSize: 10),
                            ),
                            selected: applied &&
                                (choice[slot.key] ?? 0) == slotChoiceNone,
                            onSelected: applied
                                ? (_) => onChoose(slot.key, slotChoiceNone)
                                : null,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The kit a character can wear, grouped by where it goes.
///
/// Only pieces this rig can actually hold are listed. A Polygon character has
/// no shoulder or knee joints to hang anything from, so offering its pack's
/// pauldrons would be offering something that cannot be done.
class AttachmentPanel extends StatelessWidget {
  const AttachmentPanel({
    required this.candidates,
    required this.skeleton,
    required this.worn,
    required this.onToggle,
    required this.onClear,
    super.key,
  });

  final List<AssetItem> candidates;
  final SkeletonAnimation skeleton;
  final Set<String> worn;
  final void Function(AssetItem asset) onToggle;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    // Grouped in the table's own order, so the head comes before the hands
    // however the files happen to be named.
    final grouped = <String, List<AssetItem>>{};
    for (final point in attachPoints) {
      for (final asset in candidates) {
        if (attachPointFor(asset.name)?.name != point.name) continue;
        if (attachmentBoneFor(
              attachmentName: asset.name,
              skeleton: skeleton,
            ) ==
            null) {
          continue;
        }
        grouped.putIfAbsent(point.name, () => <AssetItem>[]).add(asset);
      }
    }

    if (grouped.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Text(
          'This pack has attachments, but none of them fit this rig.',
          style: TextStyle(color: Colors.black54, fontSize: 12),
        ),
      );
    }

    return Container(
      constraints: const BoxConstraints(maxHeight: 200),
      decoration: const BoxDecoration(
        color: Color(0xfffafbfe),
        border: Border(bottom: BorderSide(color: Colors.black12)),
      ),
      child: SingleChildScrollView(
        key: const PageStorageKey('attachment-panel'),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'One piece per body part; hold Shift or Ctrl to add another. '
                    'Placed by name: the file says nothing about where it goes.',
                    style: TextStyle(color: Colors.black54, fontSize: 11),
                  ),
                ),
                if (worn.isNotEmpty)
                  TextButton(onPressed: onClear, child: const Text('Take off all')),
              ],
            ),
            for (final entry in grouped.entries) ...[
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 4),
                child: Text(
                  entry.key,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 11,
                  ),
                ),
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final asset in entry.value)
                    FilterChip(
                      label: Text(
                        attachmentDisplayName(asset.name),
                        style: const TextStyle(fontSize: 11),
                      ),
                      selected: worn.contains(asset.path),
                      onSelected: (_) => onToggle(asset),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The camera of a 3D viewport: where it looks from and where the model sits.
class ViewportCamera {
  ViewportCamera({
    this.yaw = -0.6,
    this.pitch = 0.35,
    this.zoom = 1,
    this.panX = 0,
    this.panY = 0,
  });

  double yaw;
  double pitch;
  double zoom;
  double panX;
  double panY;

  /// Back to the framing a model opens with.
  void reset() {
    yaw = -0.6;
    pitch = 0.35;
    zoom = 1;
    panX = 0;
    panY = 0;
  }
}

/// How fast the wheel zooms: one notch is this many times closer or further.
const viewportZoomStep = 1.1;
const viewportZoomMin = 0.2;
const viewportZoomMax = 6.0;

/// How far a key held for one second flies, as a fraction of the view.
const viewportFlySpeed = 0.9;

/// Mouse and keyboard for a 3D viewport, the way an engine viewport works.
///
/// Hold the left button and move to look around; the cursor disappears while
/// held and comes back when released, so the drag can go as far as it likes.
/// Hold the right or middle button to pan. The wheel zooms. While any button
/// is held, W/S move the model closer and further, A/D and Q/E slide it, so
/// a long drag is not the only way to get somewhere. Dragging up tilts the
/// view so the model turns *towards* you, which is what a hand on a globe
/// does; the earlier version had it backwards.
///
/// One controller serves the model preview and the animation preview, which
/// used to have two different sets of controls -- the animation one could not
/// zoom or tilt at all, which is most of why it felt wrong.
class ViewportController extends StatefulWidget {
  const ViewportController({
    required this.camera,
    required this.onChanged,
    required this.child,
    super.key,
  });

  final ViewportCamera camera;

  /// Called whenever the camera moves. The caller redraws.
  final VoidCallback onChanged;
  final Widget child;

  @override
  State<ViewportController> createState() => _ViewportControllerState();
}

class _ViewportControllerState extends State<ViewportController>
    with SingleTickerProviderStateMixin {
  int _buttonsDown = 0;
  Ticker? _flyTicker;
  Duration _lastTick = Duration.zero;
  final FocusNode _focus = FocusNode(debugLabel: 'viewport');

  @override
  void dispose() {
    _flyTicker?.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _startFlying() {
    _lastTick = Duration.zero;
    _flyTicker ??= createTicker(_fly);
    if (!_flyTicker!.isActive) _flyTicker!.start();
  }

  void _stopFlying() {
    _flyTicker?.stop();
  }

  /// Applies whatever keys are held, once per frame while a button is down.
  void _fly(Duration elapsed) {
    final dt = _lastTick == Duration.zero
        ? 0.0
        : (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    if (dt <= 0) return;
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    var moved = false;
    final camera = widget.camera;
    final step = viewportFlySpeed * dt;
    if (keys.contains(LogicalKeyboardKey.keyW)) {
      camera.zoom = (camera.zoom * (1 + step)).clamp(viewportZoomMin, viewportZoomMax);
      moved = true;
    }
    if (keys.contains(LogicalKeyboardKey.keyS)) {
      camera.zoom = (camera.zoom / (1 + step)).clamp(viewportZoomMin, viewportZoomMax);
      moved = true;
    }
    if (keys.contains(LogicalKeyboardKey.keyA)) {
      camera.panX += step;
      moved = true;
    }
    if (keys.contains(LogicalKeyboardKey.keyD)) {
      camera.panX -= step;
      moved = true;
    }
    if (keys.contains(LogicalKeyboardKey.keyE)) {
      camera.panY -= step;
      moved = true;
    }
    if (keys.contains(LogicalKeyboardKey.keyQ)) {
      camera.panY += step;
      moved = true;
    }
    if (moved) widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final camera = widget.camera;
    return Focus(
      focusNode: _focus,
      child: MouseRegion(
        // The cursor goes away while a button is held so the drag reads as
        // grabbing the view rather than sliding a pointer across it.
        cursor: _buttonsDown != 0
            ? SystemMouseCursors.none
            : SystemMouseCursors.basic,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            _focus.requestFocus();
            setState(() => _buttonsDown = event.buttons);
            _startFlying();
          },
          onPointerUp: (event) {
            setState(() => _buttonsDown = event.buttons);
            if (event.buttons == 0) _stopFlying();
          },
          onPointerCancel: (event) {
            setState(() => _buttonsDown = 0);
            _stopFlying();
          },
          onPointerMove: (event) {
            if (event.buttons == 0) return;
            final size = context.size;
            final shorter = size == null
                ? 400.0
                : math.max(1.0, math.min(size.width, size.height));
            if (event.buttons & kPrimaryMouseButton != 0) {
              camera.yaw += event.delta.dx * .01;
              camera.pitch = (camera.pitch - event.delta.dy * .01)
                  .clamp(-1.45, 1.45)
                  .toDouble();
            } else {
              camera.panX += event.delta.dx / shorter;
              camera.panY -= event.delta.dy / shorter;
            }
            widget.onChanged();
          },
          onPointerSignal: (event) {
            if (event is! PointerScrollEvent) return;
            camera.zoom =
                (camera.zoom *
                        (event.scrollDelta.dy > 0
                            ? 1 / viewportZoomStep
                            : viewportZoomStep))
                    .clamp(viewportZoomMin, viewportZoomMax)
                    .toDouble();
            widget.onChanged();
          },
          child: widget.child,
        ),
      ),
    );
  }
}

/// The strip of controls above the 3D viewport.
///
/// These used to float over the model in the top-right corner, which is where
/// a model's head usually is. Wrapping keeps every control reachable at any
/// panel width instead of running off the edge.
class ModelToolbarBar extends StatelessWidget {
  const ModelToolbarBar({required this.children, super.key});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xfff4f6fa),
        border: Border(bottom: BorderSide(color: Colors.black12)),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: children,
      ),
    );
  }
}

/// One switchable shading channel.
class ShadingChannel {
  const ShadingChannel({
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
}

/// The per-channel switches over the 3D preview.
///
/// Only channels the model actually carries are listed, so the panel is empty
/// for a flat-colour collision hull and four rows deep for a full PBR-ish
/// material. Switching one off answers "what is this channel doing?", which
/// staring at the combined result cannot.
class ShadingChannelPanel extends StatelessWidget {
  const ShadingChannelPanel({required this.channels, super.key});

  final List<ShadingChannel> channels;

  @override
  Widget build(BuildContext context) {
    if (channels.isEmpty) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: .9),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.black12),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (final channel in channels)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(channel.label),
                Switch(value: channel.value, onChanged: channel.onChanged),
              ],
            ),
        ],
      ),
    );
  }
}

class MaterialSummaryRow extends StatelessWidget {
  const MaterialSummaryRow({required this.material, super.key});

  final MeshMaterial material;

  @override
  Widget build(BuildContext context) {
    final image = material.textureImage;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: material.color,
              border: Border.all(color: Colors.black26),
              borderRadius: BorderRadius.circular(4),
            ),
            clipBehavior: Clip.antiAlias,
            child: image == null
                ? null
                : RawImage(image: image, fit: BoxFit.cover),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  material.name.isEmpty ? '(unnamed material)' : material.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12.5),
                ),
                Text(
                  materialSummaryLine(
                    material,
                    width: image?.width,
                    height: image?.height,
                  ),
                  style: TextStyle(
                    fontSize: 11,
                    color: image == null && material.texturesMissing
                        ? const Color(0xffb3261e)
                        : Colors.black54,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class TextureDiscoveryBox extends StatelessWidget {
  const TextureDiscoveryBox({
    required this.title,
    required this.message,
    required this.entries,
    required this.onActivateAsset,
    this.mesh,
    super.key,
  });

  /// Present once the model has been read, so the box can show what the
  /// material actually is instead of only listing paths.
  final MeshModel? mesh;

  final String title;
  final String message;
  final List<TextureDiscoveryEntry> entries;

  /// A model whose materials carry no texture at all is not a problem to be
  /// solved -- Synty collision hulls, for instance, are a flat colour. Saying
  /// so beats implying something is missing.
  /// Every material asked for textures and none of them resolved.
  ///
  /// Distinct from [_isDeliberatelyUntextured]: this model is meant to be
  /// textured and the links are broken.
  bool get _allTextureLinksBroken =>
      mesh != null &&
      mesh!.materials.isNotEmpty &&
      mesh!.materials.every((material) => material.texturesMissing);

  bool get _isDeliberatelyUntextured =>
      mesh != null &&
      mesh!.materials.isNotEmpty &&
      mesh!.materials.every(
        (material) =>
            material.textures.isEmpty &&
            material.resolvedTextures.isEmpty &&
            !material.hasEmbeddedTexture,
      );
  final ValueChanged<AssetItem> onActivateAsset;

  String _copyablePath(String value) {
    var path = value;
    final arrowIndex = path.indexOf(' -> ');
    if (arrowIndex >= 0) {
      path = path.substring(arrowIndex + 4);
    }
    final markerIndex = path.indexOf(' (');
    if (markerIndex >= 0) {
      path = path.substring(0, markerIndex);
    }
    return path.trim();
  }

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: Colors.black12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              _allTextureLinksBroken
                  ? 'This model is meant to be textured, but none of the '
                        'images its materials name could be found. It is '
                        'rendering as flat colour because the links are '
                        'broken, not because it has no textures.'
                  : _isDeliberatelyUntextured
                  ? 'This model has no textures: its material is a flat '
                        'colour. Collision hulls and blockout meshes normally '
                        'look like this.'
                  : message,
              style: TextStyle(
                color: _allTextureLinksBroken
                    ? const Color(0xffb3261e)
                    : Colors.black54,
              ),
            ),
            if (mesh != null && mesh!.materials.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final material in mesh!.materials.take(4))
                MaterialSummaryRow(material: material),
            ],
            const SizedBox(height: 8),
            for (final entry in entries.take(10))
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: entry.jumpAsset == null
                          ? null
                          : () => onActivateAsset(entry.jumpAsset!),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: TextureEntryLabel(
                          label: entry.label,
                          linked: entry.jumpAsset != null,
                        ),
                      ),
                    ),
                  ),
                  if (entry.jumpAsset != null)
                    IconButton(
                      tooltip: 'Open texture asset',
                      icon: const Icon(Icons.open_in_new, size: 16),
                      onPressed: () => onActivateAsset(entry.jumpAsset!),
                    ),
                  IconButton(
                    tooltip: 'Copy texture path',
                    icon: const Icon(Icons.content_copy, size: 16),
                    onPressed: () async {
                      final copyPath = entry.copyPath.isEmpty
                          ? _copyablePath(entry.label)
                          : entry.copyPath;
                      if (copyPath.isEmpty) return;
                      await Clipboard.setData(ClipboardData(text: copyPath));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Texture path copied.')),
                      );
                    },
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

Future<List<String>> loadModelTextureReferences(
  AssetItem asset,
  List<AssetItem> allAssets,
) async {
  final entries = await loadModelTextureReferenceEntries(asset, allAssets);
  return entries.map((entry) => entry.label).toList();
}

/// Number of texture-reference scans started. Test visibility only: the
/// diagnostics panel must not restart one per rebuild.
int textureReferenceScanCount = 0;

Future<List<TextureDiscoveryEntry>> loadModelTextureReferenceEntries(
  AssetItem asset,
  List<AssetItem> allAssets,
) async {
  if (!previewableModelExts.contains(asset.ext)) return const [];
  textureReferenceScanCount += 1;
  // Shares the import with the 3D preview instead of spawning a second helper.
  final mesh = await MeshLoadCache.load(asset, allAssets: allAssets);
  return mesh.allTexturePaths.map((path) {
    final resolved = resolveTextureReference(
      asset.path,
      path,
      allAssets: allAssets,
      allowFallbackLookup: false,
    );
    final existingPath = resolved ?? path;
    final byPath = _catalogByNormalizedPath(allAssets);
    final key = normalizePathKey(existingPath);
    final exists = isZipVirtualPath(existingPath)
        ? byPath.containsKey(key)
        : File(existingPath).existsSync();
    // The same lookup the existence test just did, so a loose texture that
    // is on disk but outside the catalog still jumps nowhere, as before.
    final jumpAsset = exists ? byPath[key] : null;
    // The label is built from `exists`; nothing may parse it back out.
    late final String label;
    if (resolved == null || resolved == path) {
      label = '$path ${exists ? "(found)" : "(missing)"}';
    } else {
      label = '$path -> $resolved ${exists ? "(found)" : "(missing)"}';
    }
    return TextureDiscoveryEntry(
      label: label,
      copyPath: existingPath,
      resolved: exists,
      jumpAsset: jumpAsset,
    );
  }).toList();
}

/// The one place asset ids are built.
///
/// Identity is *where an asset is*, never what it currently contains. Ids used
/// to embed size and modified time, so editing a file changed its id and it
/// silently dropped out of saved projects and lost its ignore flag.
///
/// Rules:
///  - separators normalised to `/`
///  - lowercased, because the app is Windows-first and its paths are
///    case-insensitive (a Linux port would need to revisit this)
///  - [relativePath] is relative to [sourceRoot] and must NOT carry the
///    `sourceName/` display prefix, which duplicates the source root
///  - readable, not hashed: these strings show up in the database and in bug
///    reports, and a debuggable id is worth more than a short one
///
/// ZIP entries pass a relative path of the form `pack.zip!/Textures/wall.png`.
String buildAssetId({
  required String sourceRoot,
  required String relativePath,
}) {
  String normalize(String value) =>
      value.trim().replaceAll('\\', '/').toLowerCase();
  return 'asset:v2:${normalize(sourceRoot)}|${normalize(relativePath)}';
}

/// Strips the `sourceName/` display prefix that [AssetItem.relativePath]
/// carries, so stored rows can be mapped back to an id.
String assetIdRelativePathFromStored({
  required String relativePath,
  required String sourceName,
}) {
  final prefix = '$sourceName/';
  final normalized = relativePath.replaceAll('\\', '/');
  if (normalized.toLowerCase().startsWith(prefix.toLowerCase())) {
    return normalized.substring(prefix.length);
  }
  return normalized;
}

String normalizePathKey(String value) {
  return value.trim().toLowerCase().replaceAll('/', '\\');
}

/// The last `/` or `\` in a path, or -1.
///
/// Not `lastIndexOf(RegExp(...))`: a `Pattern` search walks the string from
/// the front for every position it tries, and these paths are long. Over the
/// catalog that one call was 2.6 s of the 4.3 s the two index builds spent,
/// which is 2.6 s of frozen window. A scan backwards over code units is the
/// same answer in 0.1 s.
int lastPathSeparator(String value) {
  for (var index = value.length - 1; index >= 0; index -= 1) {
    final unit = value.codeUnitAt(index);
    if (unit == 0x2F || unit == 0x5C) return index;
  }
  return -1;
}

// Shared by the texture scoring paths, which run per candidate per material.
// Rebuilding these inside the scorers dominated relink cost.
final _extensionPattern = RegExp(r'\.[^.]+$');
final _nonAlphanumericPattern = RegExp(r'[^a-z0-9]+');
final _texturePrefixPattern = RegExp(r'^(?:t|tx|tex|texture)_');

/// The marker a download folder adds to a second copy of a file.
///
/// Deliberately narrow: a trailing `_01` is part of the name, so only a
/// number set off by a space or parentheses counts, plus a literal `copy`.
final _duplicateCopyPattern = RegExp(
  r'(?:[ ]+[(]?[0-9]{1,2}[)]?|[ _-]*copy)+$',
);

/// Texture names that mean the same thing rarely spell it the same way.
///
/// A model may ask for `PolygonApocalypse_Texture_01_A 1` while its own pack
/// ships `T_PolygonApocalypse_01`: an exporter prefix, a dropped variant
/// letter, and a duplicate-copy suffix Windows added on the way through a
/// download folder. Stripping that noise is what lets the two be compared.
String stripTextureNameNoise(String base) {
  var value = base.toLowerCase().trim();
  value = value.replaceFirst(_texturePrefixPattern, '');
  value = value.replaceFirst(_duplicateCopyPattern, '');
  return value.trim();
}

/// The parts of a texture name that actually distinguish it.
///
/// Single characters and the word "texture" are dropped: a variant letter and
/// a word that appears in most of the library identify nothing on their own.
/// Numbers are kept, but callers must not treat a shared number as evidence --
/// a pack is full of `_01`.
List<String> textureNameTokens(String base) {
  const generic = {'texture', 'textures', 'tex', 'mat', 'material', 'diffuse'};
  return [
    for (final token in stripTextureNameNoise(
      base,
    ).split(_nonAlphanumericPattern))
      if (token.length > 1 && !generic.contains(token)) token,
  ];
}

/// Whether a token carries identity rather than just position in a set.
bool _isDistinctiveToken(String token) =>
    token.length >= 4 && !RegExp(r'^[0-9]+$').hasMatch(token);

/// Words that name which *channel* a texture is, not what it depicts.
const _textureChannelWords = {
  'emissive',
  'emission',
  'glow',
  'normal',
  'normals',
  'bump',
  'specular',
  'spec',
  'gloss',
  'roughness',
  'metallic',
  'metalness',
  'occlusion',
  'opacity',
  'alpha',
  'height',
  'displacement',
};

/// The channel a texture name declares itself to be, or the empty string.
String textureChannelWord(String base) {
  for (final token in textureNameTokens(base)) {
    if (_textureChannelWords.contains(token)) return token;
  }
  return '';
}

/// Whether two texture names describe the same channel.
///
/// `PolygonApocalypse_Emissive_01` and `PolygonApocalypse_01` share every
/// distinctive word they have, so word overlap alone would bind an emissive
/// slot to the base atlas -- and an emissive map added at full strength over
/// its own base colour washes a model out to grey. A name that declares a
/// channel may only match one that declares the same channel, and a name that
/// declares none may only match another that declares none.
bool textureChannelsAgree(String requestedBase, String candidateBase) =>
    textureChannelWord(requestedBase) == textureChannelWord(candidateBase);

final _pathSeparatorPattern = RegExp(r'[\\/]');
final _paletteTailPattern = RegExp(r'(?:^|_)(texture|tex)(?:_|$).*');

/// How many words a texture name puts in front of its palette tail.
///
/// `PolygonSciFiSpace_Texture_01_A` says one thing before `Texture_01_A`;
/// `PolygonSciFiSpace_Signs_Texture_01_A` says two, and that second word is a
/// different atlas rather than a spelling of the same one. Used to separate
/// candidates whose tails match, which otherwise tie.
int _qualifierCount(String base) {
  final match = _paletteTailPattern.firstMatch(base);
  final head = match == null ? base : base.substring(0, match.start);
  return textureNameTokens(head).length;
}

int? _catalogByPathIdentity;
Map<String, AssetItem>? _catalogByPathCache;

/// The catalog keyed on its own normalized paths.
///
/// Three places asked the catalog the same question -- is this exact path in
/// it, and which asset is it -- and all three answered by walking all 221,183
/// assets, normalizing each path on the way past. That walk measures 284 ms,
/// and [resolveTextureReference] paid it once per texture reference, so a
/// model with a dozen materials paid it thirty times. It was more than the
/// rest of the render put together.
///
/// Exact equality is what a map is for, so the answers are identical and the
/// walks are gone. Where a path appears twice the first asset wins, which is
/// what the loops this replaced did.
///
/// It costs about 20 MB beside a catalog of this size, which is the trade.
Map<String, AssetItem> _catalogByNormalizedPath(List<AssetItem> allAssets) {
  final identity = identityHashCode(allAssets) ^ allAssets.length;
  final cached = _catalogByPathCache;
  if (cached != null && _catalogByPathIdentity == identity) return cached;
  final byPath = <String, AssetItem>{};
  for (final asset in allAssets) {
    byPath.putIfAbsent(normalizePathKey(asset.path), () => asset);
  }
  _catalogByPathIdentity = identity;
  _catalogByPathCache = byPath;
  return byPath;
}

String? resolveTextureReference(
  String modelPath,
  String texturePath, {
  List<AssetItem> allAssets = const [],
  bool allowFallbackLookup = true,
}) {
  final trimmed = texturePath.trim();
  if (trimmed.isEmpty) return null;
  final isAbsolute =
      RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed) || trimmed.startsWith(r'\\');
  if (isAbsolute && File(trimmed).existsSync()) {
    fbxLog('Resolved absolute texture path: $trimmed');
    return trimmed;
  }

  final zipModel = parseZipVirtualPath(modelPath);
  if (zipModel != null && !isAbsolute) {
    final zipRelativeEntry = resolveZipRelativeEntryPath(
      zipModel.entryPath,
      trimmed,
    );
    final zipVirtualCandidate = buildZipVirtualPath(
      zipModel.zipPath,
      zipRelativeEntry,
    );
    final hasZipCandidate = _catalogByNormalizedPath(
      allAssets,
    ).containsKey(normalizePathKey(zipVirtualCandidate));
    if (hasZipCandidate) {
      fbxLog(
        'Resolved ZIP-relative texture path: $trimmed -> $zipVirtualCandidate',
      );
      return zipVirtualCandidate;
    }
  }

  final relativeCandidate = isAbsolute
      ? trimmed
      : '${parentPath(modelPath)}${Platform.pathSeparator}${trimmed.replaceAll('/', Platform.pathSeparator)}';
  if (File(relativeCandidate).existsSync()) {
    fbxLog('Resolved relative texture path: $trimmed -> $relativeCandidate');
    return relativeCandidate;
  }
  final relinked = findDeterministicTextureRelink(
    modelPath,
    trimmed,
    allAssets,
  );
  if (relinked != null) {
    fbxLog('Resolved deterministic texture relink: $trimmed -> $relinked');
    return relinked;
  }
  if (!allowFallbackLookup) {
    fbxLog(
      'Failed to resolve texture without fallback: $trimmed (model: $modelPath)',
    );
    return null;
  }
  final fallback = findFallbackTexture(modelPath, trimmed, allAssets);
  fbxLog(
    fallback == null
        ? 'Failed to resolve texture: $trimmed (model: $modelPath)'
        : 'Resolved fallback texture path: $trimmed -> $fallback',
  );
  return fallback;
}

/// Directory names from a texture reference that could identify the pack it
/// belongs to.
///
/// Generic folders carry no identity: half the packs in a library have a
/// `Textures` folder, so matching on that would relink across unrelated packs.
Set<String> texturePackHints(String texturePath) {
  const generic = {
    'textures',
    'texture',
    'misc',
    'materials',
    'material',
    'sourcefiles',
    'source files',
    'assets',
    'content',
    'maps',
  };
  final segments = texturePath
      .replaceAll('\\', '/')
      .split('/')
      .map((segment) => segment.trim().toLowerCase())
      .toList();
  if (segments.isNotEmpty) segments.removeLast(); // the file name itself
  return segments
      .where(
        (segment) =>
            segment.isNotEmpty &&
            segment != '.' &&
            segment != '..' &&
            !generic.contains(segment),
      )
      .toSet();
}

/// Whether [candidatePath] may satisfy a reference that points outside its own
/// archive.
///
/// Synty source files routinely reference a sibling pack, so refusing to leave
/// the archive leaves those models untextured. Crossing needs strong evidence:
/// the file names match exactly, and the reference names a folder that also
/// appears in the candidate's path. Without the second test, a texture called
/// `Texture_01_A.png` would match the same name in a dozen unrelated packs.
bool canRelinkAcrossContainers({
  required String texturePath,
  required String candidatePath,
  required String requestedBase,
  required String candidateBase,
}) {
  if (requestedBase != candidateBase) return false;
  final hints = texturePackHints(texturePath);
  if (hints.isEmpty) return false;
  final candidateLower = candidatePath.toLowerCase().replaceAll('\\', '/');
  return hints.any((hint) => candidateLower.contains(hint));
}

/// Whether [asset] sits in the same container as the model described by
/// [modelPathLower] and [zipModel].
///
/// This is the definition of "beside the model" that the index below encodes,
/// and the one the equivalence test holds it to.
bool _textureSitsBeside(
  AssetItem asset,
  String modelPathLower,
  ZipVirtualPath? zipModel,
) {
  if (zipModel != null) {
    final zipCandidate = parseZipVirtualPath(asset.path);
    return zipCandidate != null &&
        normalizePathKey(zipCandidate.zipPath) ==
            normalizePathKey(zipModel.zipPath);
  }
  if (isZipVirtualPath(asset.path)) return false;
  final sourceLower = asset.sourceRoot.toLowerCase().replaceAll('\\', '/');
  return modelPathLower.startsWith(sourceLower);
}

/// Which container [asset] lives in, or null when it lives in none.
///
/// A `zip:` path that parses to nothing is in no container rather than in
/// every one, which is what the walk this replaced did with it.
String? _textureContainerKey(AssetItem asset) {
  if (isZipVirtualPath(asset.path)) {
    final zip = parseZipVirtualPath(asset.path);
    if (zip == null) return null;
    return 'zip:${normalizePathKey(zip.zipPath)}';
  }
  return 'root:${asset.sourceRoot.toLowerCase().replaceAll('\\', '/')}';
}

/// The textures in one container, and where each sat in the catalog.
class _ContainerTextures {
  _ContainerTextures(this.assets, this.catalogIndices);

  final List<AssetItem> assets;

  /// Read only when a model sits under several nested source roots, where the
  /// buckets have to be merged back into the order the catalog had them in.
  final List<int> catalogIndices;
}

/// Every texture in the catalog, bucketed by container and by name.
///
/// Relinking used to partition the catalog per model, keeping one cached
/// answer keyed on the model path. That is the right trade for somebody
/// clicking through models, and the wrong one for a run that renders the
/// library: every asset is a different model, so every model paid a walk of
/// the whole catalog. The walk cost 169 ms at 26,000 assets, which is what
/// the catalog held when that cache was written, and 2,032 ms at the 221,183
/// it holds now -- the whole of the two seconds a render took.
///
/// Nothing in the partition depended on the model path, only on which
/// container the model is in, so it is built once per catalog and every model
/// after the first reads it instead of rebuilding it.
class _TextureIndex {
  _TextureIndex(this.byContainer, this.byBaseName, this.sourceRootKeys);

  final Map<String, _ContainerTextures> byContainer;

  /// File name without its extension -> the textures carrying that name.
  ///
  /// Crossing containers demands an exact name match, so this is the whole of
  /// that search rather than a filter over the catalog.
  final Map<String, List<AssetItem>> byBaseName;

  /// The distinct source roots of the textures outside archives, normalized
  /// the way [_textureSitsBeside] compares them.
  final List<String> sourceRootKeys;
}

int? _textureIndexIdentity;
_TextureIndex? _textureIndexCache;

_TextureIndex _textureIndexOf(List<AssetItem> allAssets) {
  final identity = identityHashCode(allAssets) ^ allAssets.length;
  final cached = _textureIndexCache;
  if (cached != null && _textureIndexIdentity == identity) return cached;
  countUiStage('texture index build');

  final byContainer = <String, _ContainerTextures>{};
  final byBaseName = <String, List<AssetItem>>{};
  final roots = <String>{};
  for (var index = 0; index < allAssets.length; index += 1) {
    final asset = allAssets[index];
    if (!textureExts.contains(asset.ext)) continue;
    // twinStem, not a regex replace: the same answer for every name with an
    // extension, without a pattern walk per texture, and the lookup side in
    // `_textureAssetFor` keys on twinStem -- so the two now agree by
    // construction rather than by both happening to strip the same thing.
    final base = twinStem(asset.name);
    (byBaseName[base] ??= <AssetItem>[]).add(asset);
    final key = _textureContainerKey(asset);
    if (key == null) continue;
    if (key.startsWith('root:')) roots.add(key.substring('root:'.length));
    final bucket =
        byContainer[key] ??= _ContainerTextures(<AssetItem>[], <int>[]);
    bucket.assets.add(asset);
    bucket.catalogIndices.add(index);
  }

  final result = _TextureIndex(byContainer, byBaseName, roots.toList());
  _textureIndexIdentity = identity;
  _textureIndexCache = result;
  return result;
}

/// The containers a model belongs to.
///
/// More than one only where source roots nest: a deeper root and the root
/// above it both prefix the model's path, and the walk this replaced counted
/// the textures under both as sitting beside the model.
List<String> _modelContainerKeys(String modelPath, _TextureIndex index) {
  final zipModel = parseZipVirtualPath(modelPath);
  if (zipModel != null) {
    return <String>['zip:${normalizePathKey(zipModel.zipPath)}'];
  }
  final modelPathLower = modelPath.toLowerCase().replaceAll('\\', '/');
  return <String>[
    for (final root in index.sourceRootKeys)
      if (modelPathLower.startsWith(root)) 'root:$root',
  ];
}

String? _sameContainerCacheKey;
int? _sameContainerCacheIdentity;
List<AssetItem>? _sameContainerCache;

/// The textures that sit beside [modelPath], in the order the catalog has
/// them.
///
/// Cached on the container rather than on the model, which is the whole
/// point: a pass over one pack asks about hundreds of models and answers all
/// of them from the same list.
List<AssetItem> _sameContainerTextures(
  String modelPath,
  List<AssetItem> allAssets,
) {
  final index = _textureIndexOf(allAssets);
  final keys = _modelContainerKeys(modelPath, index);
  if (keys.isEmpty) return const <AssetItem>[];

  final identity = identityHashCode(allAssets) ^ allAssets.length;
  final signature = keys.join('|');
  final cached = _sameContainerCache;
  if (cached != null &&
      _sameContainerCacheKey == signature &&
      _sameContainerCacheIdentity == identity) {
    return cached;
  }

  List<AssetItem> resolved;
  if (keys.length == 1) {
    resolved = index.byContainer[keys.first]?.assets ?? const <AssetItem>[];
  } else {
    final merged = <(int, AssetItem)>[];
    for (final key in keys) {
      final bucket = index.byContainer[key];
      if (bucket == null) continue;
      for (var slot = 0; slot < bucket.assets.length; slot += 1) {
        merged.add((bucket.catalogIndices[slot], bucket.assets[slot]));
      }
    }
    merged.sort((first, second) => first.$1.compareTo(second.$1));
    resolved = [for (final entry in merged) entry.$2];
  }

  _sameContainerCacheKey = signature;
  _sameContainerCacheIdentity = identity;
  _sameContainerCache = resolved;
  return resolved;
}

/// The textures named [requestedBase] that do not sit beside [modelPath].
List<AssetItem> _otherContainerTextures(
  String modelPath,
  String requestedBase,
  List<AssetItem> allAssets,
) {
  final index = _textureIndexOf(allAssets);
  final named = index.byBaseName[requestedBase];
  if (named == null) return const <AssetItem>[];
  final beside = _modelContainerKeys(modelPath, index);
  return [
    for (final asset in named)
      if (!beside.contains(_textureContainerKey(asset))) asset,
  ];
}

/// [_sameContainerTextures] by walking the catalog instead of indexing it.
///
/// Kept because it is the definition the index has to agree with: the
/// equivalence test runs both over awkward catalogs and compares. Reached
/// from the app only through `byScan`, which nothing in the app passes.
List<AssetItem> relinkSameContainerByScan(
  String modelPath,
  List<AssetItem> allAssets,
) {
  final modelPathLower = modelPath.toLowerCase().replaceAll('\\', '/');
  final zipModel = parseZipVirtualPath(modelPath);
  return [
    for (final asset in allAssets)
      if (textureExts.contains(asset.ext) &&
          _textureSitsBeside(asset, modelPathLower, zipModel))
        asset,
  ];
}

/// [_otherContainerTextures] by walking the catalog. The reference the index
/// is checked against.
List<AssetItem> relinkOtherContainersByScan(
  String modelPath,
  String requestedBase,
  List<AssetItem> allAssets,
) {
  final modelPathLower = modelPath.toLowerCase().replaceAll('\\', '/');
  final zipModel = parseZipVirtualPath(modelPath);
  return [
    for (final asset in allAssets)
      if (textureExts.contains(asset.ext) &&
          !_textureSitsBeside(asset, modelPathLower, zipModel) &&
          asset.name.toLowerCase().replaceAll(_extensionPattern, '') ==
              requestedBase)
        asset,
  ];
}

/// Pass `byScan: true` to answer from a walk of the catalog rather than from
/// the index. It exists so the equivalence test can compare the two end to
/// end -- the question that matters is not whether the partitions match but
/// whether the same texture still wins.
String? findDeterministicTextureRelink(
  String modelPath,
  String texturePath,
  List<AssetItem> allAssets, {
  bool byScan = false,
}) {
  if (allAssets.isEmpty) return null;
  final sourceCandidates = byScan
      ? relinkSameContainerByScan(modelPath, allAssets)
      : _sameContainerTextures(modelPath, allAssets);

  final requestedBase = texturePath
      .split(_pathSeparatorPattern)
      .last
      .toLowerCase()
      .replaceAll(_extensionPattern, '');
  if (requestedBase.isEmpty) return null;

  String normalize(String value) {
    return value.toLowerCase().replaceAll(_nonAlphanumericPattern, '');
  }

  final requestedNormalized = normalize(requestedBase);
  final strippedSuffix = requestedBase.contains('_')
      ? requestedBase.substring(0, requestedBase.lastIndexOf('_'))
      : requestedBase;

  String paletteTail(String value) {
    final match = _paletteTailPattern.firstMatch(value);
    if (match == null) return '';
    return normalize(value.substring(match.start));
  }

  final requestedPaletteTail = paletteTail(requestedBase);

  int score(AssetItem asset) {
    final base = asset.name.toLowerCase().replaceAll(_extensionPattern, '');
    final normalized = normalize(base);
    var value = 0;
    if (base == requestedBase) value += 120;
    if (normalized == requestedNormalized) value += 95;

    // Many source FBX files keep author-variant suffixes (eg. _Mike).
    if (strippedSuffix.isNotEmpty && base == strippedSuffix) value += 90;

    // Synty palette/source textures commonly replace author suffixes with
    // exported variants, eg. Texture_01.psd -> Texture_01_A.png.
    if (base.startsWith('${requestedBase}_')) value += 75;
    if (strippedSuffix.isNotEmpty && base.startsWith('${strippedSuffix}_')) {
      value += 70;
    }
    final candidatePaletteTail = paletteTail(base);
    if (requestedPaletteTail.isNotEmpty &&
        candidatePaletteTail == requestedPaletteTail) {
      value += 105;
      // A matching tail is not enough on its own, because a pack holds
      // several atlases that share one: PolygonSciFiSpace_Texture_01_A and
      // PolygonSciFiSpace_Signs_Texture_01_A both end in Texture_01_A, both
      // scored 105 + 25, and the tie was broken alphabetically -- which put
      // the signs sheet ahead of the atlas every model in the pack wants.
      // SM_Prop_Turret_Base_Double_01 drew in signage.
      //
      // What separates them is the qualifier in front of the tail. The
      // request names one thing before its tail (PolygonSciFiCity) and so
      // does the atlas (PolygonSciFiSpace); the signs sheet names two. A
      // request that does carry a qualifier prefers a candidate that also
      // does, by the same count.
      if (_qualifierCount(base) == _qualifierCount(requestedBase)) {
        value += 15;
      }
    }

    // Common singular/plural drift eg. window -> windows.
    if (base == '${requestedBase}s' || '${base}s' == requestedBase) {
      value += 80;
    }

    // Nothing above matched by name. Inside one container the art is one
    // consistent set, so shared distinctive words are real evidence -- but a
    // shared number alone is not, or every `_01` in the pack would match.
    if (value == 0 && textureChannelsAgree(requestedBase, base)) {
      final requestedTokens = textureNameTokens(requestedBase).toSet();
      final candidateTokens = textureNameTokens(base).toSet();
      final shared = requestedTokens.intersection(candidateTokens);
      if (shared.any(_isDistinctiveToken)) {
        value += 70 + math.min(30, (shared.length - 1) * 20);
      }
    }

    final dirLower = parentPath(asset.path).toLowerCase().replaceAll('\\', '/');
    if (dirLower.contains('/textures')) value += 20;
    // Synty demo packs keep their atlas in Demo_Textures, not Textures.
    if (dirLower.contains('textures')) value += 5;

    final modelDirLower = parentPath(
      modelPath,
    ).toLowerCase().replaceAll('\\', '/');
    if (dirLower == modelDirLower) value += 30;
    return value;
  }

  // Score once per candidate, then break ties on the normalized path so the
  // winner cannot depend on catalog order or on List.sort being stable
  // (it is not).
  final scored =
      [
        for (final asset in sourceCandidates)
          (asset: asset, score: score(asset)),
      ]..sort((a, b) {
        final byScore = b.score.compareTo(a.score);
        if (byScore != 0) return byScore;
        return normalizePathKey(
          a.asset.path,
        ).compareTo(normalizePathKey(b.asset.path));
      });

  // May be empty: the model's own archive need not contain any texture.
  if (scored.isNotEmpty && scored.first.score >= 80) {
    return scored.first.asset.path;
  }

  // Nothing good enough beside the model. The reference may legitimately point
  // at another pack, so try that, on the stricter rules above.
  final crossContainer =
      [
        // Only a name that already matches can qualify, so the rest of the
        // catalog is never visited.
        for (final asset in byScan
            ? relinkOtherContainersByScan(modelPath, requestedBase, allAssets)
            : _otherContainerTextures(modelPath, requestedBase, allAssets))
          if (canRelinkAcrossContainers(
            texturePath: texturePath,
            candidatePath: asset.path,
            requestedBase: requestedBase,
            candidateBase: asset.name.toLowerCase().replaceAll(
              _extensionPattern,
              '',
            ),
          ))
            asset,
      ]..sort(
        (a, b) => normalizePathKey(a.path).compareTo(normalizePathKey(b.path)),
      );
  if (crossContainer.isNotEmpty) return crossContainer.first.path;
  return null;
}

int? _imageAssetsIdentity;
List<AssetItem>? _imageAssetsCache;

/// Every image in the catalog, remembered between calls.
///
/// The fallback lookup runs once per unresolved texture reference, and a model
/// with a dozen unresolved materials asks thirty times. Filtering the whole
/// catalog each time is most of what made such a model freeze the window.
List<AssetItem> _imageAssetsOf(List<AssetItem> allAssets) {
  final identity = identityHashCode(allAssets) ^ allAssets.length;
  final cached = _imageAssetsCache;
  if (cached != null && _imageAssetsIdentity == identity) return cached;
  final images = [
    for (final asset in allAssets)
      if (imageExts.contains(asset.ext)) asset,
  ];
  _imageAssetsIdentity = identity;
  _imageAssetsCache = images;
  return images;
}

String? findFallbackTexture(
  String modelPath,
  String texturePath,
  List<AssetItem> allAssets,
) {
  final supported = _imageAssetsOf(allAssets);
  if (supported.isEmpty) return null;
  final modelDir = parentPath(modelPath).toLowerCase();
  final modelParent = parentPath(parentPath(modelPath)).toLowerCase();
  final sourceTokens = tokenSet(texturePath);
  if (sourceTokens.isEmpty) return null;

  final textureBase = texturePath
      .split(_pathSeparatorPattern)
      .last
      .toLowerCase()
      .replaceAll(_extensionPattern, '');

  int score(AssetItem asset) {
    final assetTokens = tokenSet(asset.name);
    var value = sourceTokens.intersection(assetTokens).length * 10;
    final lower = asset.path.toLowerCase().replaceAll('\\', '/');
    if (lower.contains('/textures/')) value += 5;
    final dir = parentPath(asset.path).toLowerCase();
    if (dir == '$modelParent${Platform.pathSeparator}textures'.toLowerCase()) {
      value += 10;
    }
    if (dir == modelDir) value += 6;
    final assetBase = asset.name.toLowerCase().replaceAll(
      _extensionPattern,
      '',
    );
    if (textureBase == assetBase) value += 25;
    return value;
  }

  // Same decorate-sort-undecorate and tie-break as the deterministic relink.
  final scored =
      [for (final asset in supported) (asset: asset, score: score(asset))]
        ..sort((a, b) {
          final byScore = b.score.compareTo(a.score);
          if (byScore != 0) return byScore;
          return normalizePathKey(
            a.asset.path,
          ).compareTo(normalizePathKey(b.asset.path));
        });

  final best = scored.first;
  return best.score > 0 ? best.asset.path : null;
}

Set<String> tokenSet(String value) {
  return value
      .toLowerCase()
      .replaceAll(_extensionPattern, '')
      .split(_nonAlphanumericPattern)
      .where(
        (token) =>
            token.length > 2 && token != 'texture' && token != 'textures',
      )
      .toSet();
}

/// One texture, read and decoded once: its pixels, its size, its average.
///
/// Pixels rather than a [ui.Image], deliberately. The image a material holds
/// is displayed, and widgets dispose what they are given, so handing the same
/// [ui.Image] to every material that wants this texture would be a
/// use-after-dispose waiting to happen. Each caller gets a fresh image built
/// from these pixels instead, which is a copy of some megabytes against the
/// hundreds of milliseconds that reading and decoding the file cost.
class TextureBitmap {
  const TextureBitmap({
    required this.rgba,
    required this.width,
    required this.height,
    required this.averageColor,
  });

  final Uint8List rgba;
  final int width;
  final int height;
  final Color? averageColor;

  int get byteCount => rgba.lengthInBytes;
}

final _textureBitmapCache = <String, TextureBitmap>{};
final _textureBitmapInFlight = <String, Future<TextureBitmap?>>{};
var _textureBitmapBytes = 0;

/// Forgets every decoded texture. Test visibility, and for a settings change
/// that should take effect without a restart.
void clearTextureBitmapCache() {
  _textureBitmapCache.clear();
  _textureBitmapBytes = 0;
}

/// Test visibility: how many textures are held, and how much they weigh.
int get textureBitmapCacheCount => _textureBitmapCache.length;
int get textureBitmapCacheBytes => _textureBitmapBytes;

/// Identifies the bytes a decoded texture came from.
///
/// A texture inside an archive is identified by the archive's own state, the
/// same way the archive cache does it, because that is what changes when the
/// pack is replaced on disk.
String? _textureStateKey(String path) {
  try {
    final zip = parseZipVirtualPath(path);
    if (zip != null) {
      final archive = _archiveStateKey(zip.zipPath);
      if (archive == null) return null;
      return 'zip:$archive:${zip.entryPath}';
    }
    final stat = File(path).statSync();
    if (stat.type == FileSystemEntityType.notFound) return null;
    return '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
  } catch (_) {
    return null;
  }
}

/// Reads and decodes [path], or hands back what a previous read decoded.
///
/// Every asset in a pack names the same atlas, and the whole of it used to be
/// read off disk and decoded again for each one. On this library the largest
/// textures cost 300-1,700 ms each in read and decode, so a pass over a pack
/// paid that per asset for bytes it had already had.
///
/// Returns null when the file cannot be read or decoded, and remembers
/// nothing in that case, so a texture that only becomes readable later is not
/// written off permanently.
Future<TextureBitmap?> textureBitmap(String path) async {
  final state = _textureStateKey(path);
  // Unreadable or gone: fall through to the uncached read, which fails the
  // same way it always did rather than differently.
  if (state == null) return _readTextureBitmap(path);

  final key = '${normalizePathKey(path)}|$state';
  final cached = _textureBitmapCache[key];
  if (cached != null) {
    // Promote for LRU eviction, as the archive cache does.
    _textureBitmapCache.remove(key);
    _textureBitmapCache[key] = cached;
    return cached;
  }

  // Four render lanes asking for one pack's atlas at the same moment would
  // otherwise each read and decode their own copy of it.
  final inFlight = _textureBitmapInFlight[key];
  if (inFlight != null) return inFlight;

  final work = _readTextureBitmap(path);
  _textureBitmapInFlight[key] = work;
  try {
    final bitmap = await work;
    if (bitmap == null) return null;
    // One texture bigger than the whole budget is used and not kept, rather
    // than emptying the cache to hold it alone.
    if (bitmap.byteCount <= maxTextureBitmapCacheBytes) {
      _textureBitmapCache[key] = bitmap;
      _textureBitmapBytes += bitmap.byteCount;
      while (_textureBitmapBytes > maxTextureBitmapCacheBytes &&
          _textureBitmapCache.isNotEmpty) {
        final oldest = _textureBitmapCache.keys.first;
        final evicted = _textureBitmapCache.remove(oldest);
        _textureBitmapBytes -= evicted?.byteCount ?? 0;
      }
    }
    return bitmap;
  } finally {
    _textureBitmapInFlight.remove(key);
  }
}

Future<TextureBitmap?> _readTextureBitmap(String path) async {
  try {
    final bytes = await readAssetBytes(path);
    if (bytes == null || bytes.isEmpty) return null;
    final image = await decodeImage(bytes);
    final width = image.width;
    final height = image.height;
    final byteData = await image.toByteData(
      format: ui.ImageByteFormat.rawRgba,
    );
    image.dispose();
    if (byteData == null) return null;
    final rgba = byteData.buffer.asUint8List();
    return TextureBitmap(
      rgba: rgba,
      width: width,
      height: height,
      averageColor: averageColorOfRgba(rgba),
    );
  } catch (error) {
    fbxLog('Texture decode failed: $path ($error)');
    return null;
  }
}

/// A [ui.Image] over [rgba], which is a copy rather than a decode.
Future<ui.Image> imageFromRgba(Uint8List rgba, int width, int height) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    done.complete,
  );
  return done.future;
}

Future<TextureBitmap?> firstTextureBitmap(List<String> paths) async {
  for (final path in paths) {
    if (!imageExts.contains(extensionOf(path))) continue;
    final bitmap = await textureBitmap(path);
    if (bitmap != null) {
      fbxLog('Texture bitmap: $path (${bitmap.width}x${bitmap.height})');
      return bitmap;
    }
    // Try the next texture candidate.
  }
  if (paths.isNotEmpty) {
    fbxLog(
      'No decodable texture image found in candidates: ${paths.join('; ')}',
    );
  }
  return null;
}

Future<Color?> firstTextureAverageColor(List<String> paths) async {
  for (final path in paths) {
    if (!imageExts.contains(extensionOf(path))) continue;
    final color = await averageImageColor(path);
    if (color != null) return color;
  }
  return null;
}

Future<ui.Image?> firstTextureImage(List<String> paths) async {
  final bitmap = await firstTextureBitmap(paths);
  if (bitmap == null) return null;
  return imageFromRgba(bitmap.rgba, bitmap.width, bitmap.height);
}

Future<ui.Image> createCheckerboardTextureImage({
  int size = 128,
  int cells = 8,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final dark = Paint()..color = const Color(0xff9ca3af);
  final light = Paint()..color = const Color(0xffe5e7eb);
  final cellSize = size / cells;

  for (var y = 0; y < cells; y += 1) {
    for (var x = 0; x < cells; x += 1) {
      final paint = (x + y).isEven ? light : dark;
      canvas.drawRect(
        Rect.fromLTWH(x * cellSize, y * cellSize, cellSize, cellSize),
        paint,
      );
    }
  }

  final picture = recorder.endRecording();
  return picture.toImage(size, size);
}

/// The average colour of raw RGBA pixels, ignoring the nearly transparent.
///
/// Sampled on a stride rather than read in full: 256 samples describe an
/// atlas well enough to tint a thumbnail, and reading every texel of a 4K
/// texture to produce one colour would cost more than the decode did.
Color? averageColorOfRgba(Uint8List data) {
  var r = 0;
  var g = 0;
  var b = 0;
  var samples = 0;
  final stride = math.max(4, (data.length / 256).floor() ~/ 4 * 4);
  for (var index = 0; index + 3 < data.length; index += stride) {
    if (data[index + 3] < 16) continue;
    r += data[index];
    g += data[index + 1];
    b += data[index + 2];
    samples += 1;
  }
  if (samples == 0) return null;
  return Color.fromARGB(255, r ~/ samples, g ~/ samples, b ~/ samples);
}

Future<Color?> averageImageColor(String path) async {
  final bitmap = await textureBitmap(path);
  return bitmap?.averageColor;
}

Future<ui.Image> decodeImage(Uint8List bytes) {
  return ui
      .instantiateImageCodec(bytes)
      .then((codec) async {
        final frame = await codec.getNextFrame();
        return frame.image;
      })
      .onError((error, stackTrace) async {
        final decoded = img.decodeImage(bytes);
        if (decoded == null) {
          throw error ?? Exception('Unsupported image format.');
        }
        final pngBytes = Uint8List.fromList(img.encodePng(decoded));
        final codec = await ui.instantiateImageCodec(pngBytes);
        final frame = await codec.getNextFrame();
        return frame.image;
      });
}

/// A scan running on a worker isolate.
///
/// Scanning walks a directory tree, stats every file and inflates every ZIP it
/// finds. On the UI isolate that froze the window for as long as the scan took,
/// with no way to stop it. Here it runs elsewhere and can be abandoned.
class ScanHandle {
  ScanHandle._(this._isolate, this._port, this._completer);

  final Isolate _isolate;
  final ReceivePort _port;
  final Completer<ScanResult> _completer;

  /// Completes with the scan, or with [ScanCancelledException] if abandoned.
  Future<ScanResult> get result => _completer.future;

  var _cancelled = false;
  bool get cancelled => _cancelled;

  /// Abandons the scan. The worker only reads the filesystem and returns a
  /// list, so there is nothing half-written to clean up.
  ///
  /// The waiting future is settled here rather than left to the port: closing
  /// the port silences the listener, so anyone awaiting the result would hang
  /// forever instead of learning the scan was stopped.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _isolate.kill(priority: Isolate.immediate);
    if (!_completer.isCompleted) {
      _completer.completeError(const ScanCancelledException());
    }
    _port.close();
  }
}

class ScanCancelledException implements Exception {
  const ScanCancelledException();
  @override
  String toString() => 'Scan cancelled';
}

class ScanBootstrap {
  const ScanBootstrap(this.sendPort, this.rootPath);
  final SendPort sendPort;
  final String rootPath;
}

/// Worker entry point. Top-level by necessity: isolates are spawned by
/// function reference, and a closure here would capture its surroundings.
Future<void> scanWorkerEntry(ScanBootstrap bootstrap) async {
  try {
    final result = await scanAssetFolder(
      bootstrap.rootPath,
      onStatus: bootstrap.sendPort.send,
    );
    bootstrap.sendPort.send(result);
  } catch (error) {
    bootstrap.sendPort.send('scan failed: $error');
  }
}

/// Starts a scan on a worker isolate, reporting progress as it goes.
Future<ScanHandle> startFolderScan(
  String rootPath, {
  required void Function(ScanStatus status) onStatus,
}) async {
  // A scan walks the same archives the preview cache may be holding open, and
  // an open handle stops Windows replacing the file underneath it. Let go
  // before the walk rather than racing it.
  closeCachedArchives();
  final port = ReceivePort();
  final completer = Completer<ScanResult>();

  // A caller that cancels without awaiting the result should not produce an
  // unhandled async error. Real awaiters still see the exception; this only
  // stops an abandoned future from being reported as unhandled.
  completer.future.then((_) {}, onError: (Object _) {});

  // One listener only: a ReceivePort allows a single subscription, and the
  // isolate's exit notification arrives on this same port as a null.
  port.listen((message) {
    if (message is ScanStatus) {
      onStatus(message);
      return;
    }
    if (message is ScanResult) {
      if (!completer.isCompleted) completer.complete(message);
      port.close();
      return;
    }
    if (message == null) {
      // The worker exited without a result: killed, or it died.
      if (!completer.isCompleted) {
        completer.completeError(const ScanCancelledException());
      }
      port.close();
      return;
    }
    if (!completer.isCompleted) {
      completer.completeError(StateError(message.toString()));
    }
    port.close();
  });

  final isolate = await Isolate.spawn(
    scanWorkerEntry,
    ScanBootstrap(port.sendPort, rootPath),
    onExit: port.sendPort,
    errorsAreFatal: true,
  );

  return ScanHandle._(isolate, port, completer);
}

Future<ScanResult> scanAssetFolder(
  String rootPath, {
  required ValueChanged<ScanStatus> onStatus,
}) async {
  final root = Directory(rootPath);
  final sourceName =
      root.uri.pathSegments.where((segment) => segment.isNotEmpty).lastOrNull ??
      rootPath;
  final assets = <AssetItem>[];
  var checked = 0;
  var skippedUnsupported = 0;
  var skippedBinaryObj = 0;

  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    if (hasIgnoredFolder(entity.path, rootPath)) continue;
    checked += 1;

    final ext = extensionOf(entity.path);
    if (archiveExts.contains(ext)) {
      final zipStat = await entity.stat();
      final zipResult = await scanZipAssetEntries(
        zipPath: entity.path,
        rootPath: rootPath,
        sourceName: sourceName,
        zipModified: zipStat.modified,
      );
      assets.addAll(zipResult.assets);
      skippedUnsupported += zipResult.skippedUnsupported;
      skippedBinaryObj += zipResult.skippedBinaryObj;
      checked += zipResult.entriesInspected;
      continue;
    }

    final type = typeForExt(ext);
    if (type == 'other') {
      skippedUnsupported += 1;
      continue;
    }
    if (isAppleDoubleName(entity.uri.pathSegments.last)) {
      skippedUnsupported += 1;
      continue;
    }
    if (ext == 'obj' && await isLikelyBinaryObj(entity)) {
      skippedBinaryObj += 1;
      continue;
    }

    final stat = await entity.stat();
    final relativePath = relativeTo(entity.path, rootPath);
    assets.add(
      AssetItem(
        id: buildAssetId(sourceRoot: rootPath, relativePath: relativePath),
        name: entity.uri.pathSegments.last,
        path: entity.path,
        relativePath: '$sourceName/$relativePath',
        sourceRoot: rootPath,
        sourceName: sourceName,
        ext: ext,
        type: type,
        size: stat.size,
        modified: stat.modified,
        tags: inferTags(entity.uri.pathSegments.last, relativePath, type, ext),
      ),
    );

    if (checked % 250 == 0) {
      onStatus(
        ScanStatus(
          'Scanning $sourceName',
          '$checked files checked, ${assets.length} assets cataloged',
        ),
      );
      await Future<void>.delayed(Duration.zero);
    }
  }

  return ScanResult(
    assets: assets,
    skippedUnsupported: skippedUnsupported,
    skippedBinaryObj: skippedBinaryObj,
  );
}

Future<ZipAssetScanResult> scanZipAssetEntries({
  required String zipPath,
  required String rootPath,
  required String sourceName,
  required DateTime zipModified,
}) async {
  final zipFile = File(zipPath);
  if (!zipFile.existsSync()) {
    return const ZipAssetScanResult(
      assets: [],
      skippedUnsupported: 0,
      skippedBinaryObj: 0,
      entriesInspected: 0,
    );
  }

  // Read through the archive's own directory rather than loading the file.
  // Every entry below needs only its name, its size and -- for an OBJ -- its
  // first few bytes, all of which the directory and an on-demand inflate
  // provide. Slurping instead is what forced the byte cap this scan used to
  // give up at, and a scan is the one place giving up is invisible: the
  // archive simply contributed no rows.
  InputFileStream? stream;
  try {
    stream = InputFileStream(zipPath);
    final archive = ZipDecoder().decodeStream(stream, verify: false);
    final zipRelative = relativeTo(zipPath, rootPath).replaceAll('\\', '/');
    final assets = <AssetItem>[];
    var skippedUnsupported = 0;
    var skippedBinaryObj = 0;
    var entriesInspected = 0;

    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      if (entriesInspected >= maxZipEntriesToInspect) break;
      entriesInspected += 1;

      final entryPath = entry.name.replaceAll('\\', '/');
      if (entryPath.isEmpty) continue;
      if (hasIgnoredArchiveFolder(entryPath)) continue;

      final ext = extensionOf(entryPath);
      final type = typeForExt(ext);
      if (type == 'other') {
        skippedUnsupported += 1;
        continue;
      }

      if (ext == 'obj') {
        // Read without letting the entry keep its decompressed bytes: a pack
        // ships hundreds of OBJs and `entry.content` caches every one of them
        // on the archive for as long as the scan holds it.
        if (isLikelyBinaryObjBytes(archiveEntryBytes(entry))) {
          skippedBinaryObj += 1;
          continue;
        }
      }

      final name = entryPath.split('/').last;
      if (isAppleDoubleName(name)) {
        skippedUnsupported += 1;
        continue;
      }
      final relativePath = '$sourceName/$zipRelative!/$entryPath';
      assets.add(
        AssetItem(
          id: buildAssetId(
            sourceRoot: rootPath,
            relativePath: '$zipRelative!/$entryPath',
          ),
          name: name,
          path: buildZipVirtualPath(zipPath, entryPath),
          relativePath: relativePath,
          sourceRoot: rootPath,
          sourceName: sourceName,
          ext: ext,
          type: type,
          size: entry.size,
          modified: zipModified,
          tags: inferTags(name, relativePath, type, ext),
        ),
      );
    }

    return ZipAssetScanResult(
      assets: assets,
      skippedUnsupported: skippedUnsupported,
      skippedBinaryObj: skippedBinaryObj,
      entriesInspected: entriesInspected,
    );
  } catch (error) {
    fbxLog('ZIP introspection failed for $zipPath: $error');
    return const ZipAssetScanResult(
      assets: [],
      skippedUnsupported: 0,
      skippedBinaryObj: 0,
      entriesInspected: 0,
    );
  } finally {
    // The scan is done with this archive; nothing should still hold the file
    // open once its rows exist.
    try {
      stream?.closeSync();
    } catch (_) {}
  }
}

/// Images that live in a texture folder are textures in practice: Synty and
/// most other packs put them under `Textures/`, and 1,925 of the 2,104 images
/// in the reference catalog sit there. The authoritative signal is being
/// referenced by a model, which is only known once that model has been read.
final _textureFolderPattern = RegExp(
  r'(^|[\\/])(textures?|materials?)([\\/]|$)',
  caseSensitive: false,
);

bool looksLikeTextureLocation(String relativePath) =>
    _textureFolderPattern.hasMatch(relativePath.replaceAll('\\', '/'));

/// AppleDouble sidecars: macOS writes a `._name` stub beside the real file
/// (and a `__MACOSX/` mirror inside archives) holding resource-fork metadata.
/// They carry the extension of the file they shadow but none of its content,
/// so a 268-byte "mp3" reaches the audio plugin and takes the process down.
bool isAppleDoubleName(String fileName) => fileName.startsWith('._');

bool hasIgnoredArchiveFolder(String archiveEntryPath) {
  final parts = archiveEntryPath.replaceAll('\\', '/').split('/');
  return parts.any((part) => ignoredFolderNames.contains(part.toLowerCase()));
}

String buildZipVirtualPath(String zipPath, String entryPath) {
  return 'zip:$zipPath::${entryPath.replaceAll('\\', '/')}';
}

bool isZipVirtualPath(String path) {
  return path.startsWith('zip:') && path.contains('::');
}

String resolveZipRelativeEntryPath(String modelEntryPath, String textureRef) {
  final normalizedTexture = textureRef.replaceAll('\\', '/').trim();
  final baseDirParts = modelEntryPath
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty)
      .toList();
  if (baseDirParts.isNotEmpty) {
    baseDirParts.removeLast();
  }
  final resolved = <String>[...baseDirParts];
  for (final segment in normalizedTexture.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (resolved.isNotEmpty) {
        resolved.removeLast();
      }
      continue;
    }
    resolved.add(segment);
  }
  return resolved.join('/');
}

class ZipVirtualPath {
  const ZipVirtualPath({required this.zipPath, required this.entryPath});

  final String zipPath;
  final String entryPath;
}

/// An archive held open so its entries can be read one at a time.
///
/// The stream is the point: entries inflate straight out of the file, so the
/// cost of having an archive open is its directory rather than its size, and a
/// 2GB archive is as cheap to browse as a small one.
class _OpenArchive {
  _OpenArchive({required this.stream, required this.archive, required this.key});

  final InputFileStream stream;
  final Archive archive;

  /// Size and modification time when it was opened, so a rebuilt archive is
  /// noticed rather than served stale out of the cache.
  final String key;

  void close() {
    try {
      stream.closeSync();
    } catch (_) {}
  }
}

final _zipArchiveCache = <String, _OpenArchive>{};
Timer? _zipArchiveIdleTimer;

/// Closes every open archive handle.
///
/// Called when reading goes quiet, and directly before a scan: a scan walks
/// the same archives, and on Windows a handle this cache is holding would stop
/// the user moving or replacing the file underneath it.
void closeCachedArchives() {
  _zipArchiveIdleTimer?.cancel();
  _zipArchiveIdleTimer = null;
  for (final open in _zipArchiveCache.values) {
    open.close();
  }
  _zipArchiveCache.clear();
}

void _touchZipArchiveIdleTimer() {
  _zipArchiveIdleTimer?.cancel();
  _zipArchiveIdleTimer = Timer(zipArchiveIdleTimeout, closeCachedArchives);
}

/// Identifies the bytes an open archive was read from.
String? _archiveStateKey(String zipPath) {
  try {
    final stat = File(zipPath).statSync();
    if (stat.type == FileSystemEntityType.notFound) return null;
    return '${stat.size}:${stat.modified.millisecondsSinceEpoch}';
  } catch (_) {
    return null;
  }
}

/// Reads one entry without the archive keeping its decompressed bytes.
///
/// `ArchiveFile.content` caches what it inflates on the entry, which for a
/// long-lived archive means the memory the streaming read just saved comes
/// back as soon as anything browses it. Decompressing into an output stream
/// hands back the same bytes and keeps nothing.
Uint8List archiveEntryBytes(ArchiveFile entry) {
  final out = OutputMemoryStream();
  entry.decompress(out);
  return out.getBytes();
}

ZipVirtualPath? parseZipVirtualPath(String value) {
  if (!isZipVirtualPath(value)) return null;
  final separator = value.indexOf('::');
  if (separator < 4 || separator >= value.length - 2) return null;
  final zipPath = value.substring(4, separator);
  final entryPath = value.substring(separator + 2).replaceAll('\\', '/');
  if (zipPath.isEmpty || entryPath.isEmpty) return null;
  return ZipVirtualPath(zipPath: zipPath, entryPath: entryPath);
}

_OpenArchive? _openArchive(String zipPath) {
  final stateKey = _archiveStateKey(zipPath);
  if (stateKey == null) return null;
  InputFileStream? stream;
  try {
    stream = InputFileStream(zipPath);
    return _OpenArchive(
      stream: stream,
      archive: ZipDecoder().decodeStream(stream, verify: false),
      key: stateKey,
    );
  } catch (error) {
    fbxLog('Opening archive failed for $zipPath: $error');
    try {
      stream?.closeSync();
    } catch (_) {}
    return null;
  }
}

Archive? _loadCachedArchive(String zipPath) {
  final cacheKey = normalizePathKey(zipPath);
  final cached = _zipArchiveCache[cacheKey];
  if (cached != null) {
    if (cached.key == _archiveStateKey(zipPath)) {
      // Promote recently-used entries to the end for LRU eviction.
      _zipArchiveCache.remove(cacheKey);
      _zipArchiveCache[cacheKey] = cached;
      _touchZipArchiveIdleTimer();
      return cached.archive;
    }
    // Replaced on disk since it was opened.
    _zipArchiveCache.remove(cacheKey);
    cached.close();
  }
  final open = _openArchive(zipPath);
  if (open == null) return null;
  _zipArchiveCache[cacheKey] = open;
  while (_zipArchiveCache.length > maxZipArchiveCacheEntries) {
    final oldest = _zipArchiveCache.keys.first;
    _zipArchiveCache.remove(oldest)?.close();
  }
  _touchZipArchiveIdleTimer();
  return open.archive;
}

Future<Uint8List?> readZipVirtualAssetBytesByPath(String virtualPath) async {
  final parsed = parseZipVirtualPath(virtualPath);
  if (parsed == null) return null;
  final archive = _loadCachedArchive(parsed.zipPath);
  if (archive == null) return null;
  final entry = archive.findFile(parsed.entryPath);
  if (entry == null || !entry.isFile) return null;
  try {
    return archiveEntryBytes(entry);
  } catch (error) {
    fbxLog('Reading ${parsed.entryPath} from ${parsed.zipPath} failed: $error');
    return null;
  }
}

Future<Uint8List?> readAssetBytes(String path) async {
  if (isZipVirtualPath(path)) {
    return readZipVirtualAssetBytesByPath(path);
  }
  final file = File(path);
  if (!file.existsSync()) return null;
  return file.readAsBytes();
}

bool hasIgnoredFolder(String filePath, String rootPath) {
  final relative = relativeTo(filePath, rootPath).replaceAll('\\', '/');
  final parts = relative.split('/');
  return parts.any((part) => ignoredFolderNames.contains(part.toLowerCase()));
}

String relativeTo(String path, String root) {
  final normalizedRoot = root.endsWith(Platform.pathSeparator)
      ? root
      : '$root${Platform.pathSeparator}';
  if (path.toLowerCase().startsWith(normalizedRoot.toLowerCase())) {
    return path.substring(normalizedRoot.length).replaceAll('\\', '/');
  }
  return path.replaceAll('\\', '/');
}

String extensionOf(String path) {
  final name = path.split(RegExp(r'[\\/]')).last;
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}

String typeForExt(String ext) {
  if (imageExts.contains(ext)) return 'image';
  if (audioExts.contains(ext)) return 'audio';
  if (modelExts.contains(ext)) return 'model';
  if (unrealExts.contains(ext)) return 'unreal';
  return 'other';
}

String formatBytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var unitIndex = 0;
  while (value >= 1024 && unitIndex < units.length - 1) {
    value /= 1024;
    unitIndex += 1;
  }
  final decimals = unitIndex == 0 || value >= 100 ? 0 : 1;
  return '${value.toStringAsFixed(decimals)} ${units[unitIndex]}';
}

Future<bool> isLikelyBinaryObj(File file) async {
  final stream = file.openRead(0, 4096);
  var total = 0;
  var suspicious = 0;
  await for (final chunk in stream) {
    for (final byte in chunk) {
      total += 1;
      if (byte == 0) return true;
      final textByte =
          byte == 9 ||
          byte == 10 ||
          byte == 13 ||
          (byte >= 32 && byte <= 126) ||
          byte >= 128;
      if (!textByte) suspicious += 1;
    }
  }
  if (total == 0) return false;
  return suspicious / total > .08;
}

bool isLikelyBinaryObjBytes(List<int> bytes) {
  var total = 0;
  var suspicious = 0;
  for (final byte in bytes.take(4096)) {
    total += 1;
    if (byte == 0) return true;
    final textByte =
        byte == 9 ||
        byte == 10 ||
        byte == 13 ||
        (byte >= 32 && byte <= 126) ||
        byte >= 128;
    if (!textByte) suspicious += 1;
  }
  if (total == 0) return false;
  return suspicious / total > .08;
}

enum CopyOutcome { copied, renamed, skippedMissingSource, failed }

class CopyResultEntry {
  const CopyResultEntry({
    required this.asset,
    required this.outcome,
    this.destinationPath,
    this.detail,
  });

  final AssetItem asset;
  final CopyOutcome outcome;
  final String? destinationPath;

  /// Reason for a skip, or the error text for a failure.
  final String? detail;
}

class CopyReport {
  const CopyReport(this.entries);

  final List<CopyResultEntry> entries;

  int _countOf(CopyOutcome outcome) =>
      entries.where((entry) => entry.outcome == outcome).length;

  /// Files actually written, including the ones written under a new name.
  int get copiedCount =>
      _countOf(CopyOutcome.copied) + _countOf(CopyOutcome.renamed);
  int get renamedCount => _countOf(CopyOutcome.renamed);
  int get skippedCount => _countOf(CopyOutcome.skippedMissingSource);
  int get failedCount => _countOf(CopyOutcome.failed);

  String get summaryLine {
    final parts = <String>['$copiedCount copied'];
    if (renamedCount > 0) {
      parts.add('$renamedCount renamed to avoid overwrite');
    }
    if (skippedCount > 0) {
      parts.add('$skippedCount skipped (source missing)');
    }
    if (failedCount > 0) {
      parts.add('$failedCount failed');
    }
    return parts.join(' · ');
  }
}

/// Returns [desiredPath] if it is free, otherwise the same path with an
/// incrementing ` (n)` suffix inserted before the extension. Mirrors the
/// Windows Explorer convention so renamed output reads as familiar.
String resolveNonCollidingPath(String desiredPath) {
  if (!File(desiredPath).existsSync() && !Directory(desiredPath).existsSync()) {
    return desiredPath;
  }

  final separatorIndex = desiredPath.lastIndexOf(RegExp(r'[\\/]'));
  final directory = separatorIndex < 0
      ? ''
      : desiredPath.substring(0, separatorIndex + 1);
  final fileName = desiredPath.substring(separatorIndex + 1);

  // A leading dot belongs to the name (.gitignore), not to an extension.
  final dotIndex = fileName.lastIndexOf('.');
  final hasExtension = dotIndex > 0;
  final stem = hasExtension ? fileName.substring(0, dotIndex) : fileName;
  final extension = hasExtension ? fileName.substring(dotIndex) : '';

  for (var suffix = 2; ; suffix += 1) {
    final candidate = '$directory$stem ($suffix)$extension';
    if (!File(candidate).existsSync() && !Directory(candidate).existsSync()) {
      return candidate;
    }
  }
}

Future<CopyReport> copyAssetsToTarget(
  List<AssetItem> selected,
  String target,
) async {
  final entries = <CopyResultEntry>[];
  final destinationRoot = Directory(target);
  if (!destinationRoot.existsSync()) {
    destinationRoot.createSync(recursive: true);
  }

  for (final asset in selected) {
    try {
      if (isZipVirtualPath(asset.path)) {
        final bytes = await readZipVirtualAssetBytesByPath(asset.path);
        if (bytes == null || bytes.isEmpty) {
          entries.add(
            CopyResultEntry(
              asset: asset,
              outcome: CopyOutcome.skippedMissingSource,
              detail: 'ZIP entry could not be read.',
            ),
          );
          continue;
        }
        final zipParts = parseZipVirtualPath(asset.path);
        final relativeOutput = safeZipEntryRelativePath(
          zipParts?.entryPath ?? asset.name,
          fallbackName: asset.name,
        );
        final desired =
            '$target${Platform.pathSeparator}${relativeOutput.replaceAll('/', Platform.pathSeparator)}';
        File(desired).parent.createSync(recursive: true);
        final resolved = resolveNonCollidingPath(desired);
        await File(resolved).writeAsBytes(bytes, flush: true);
        entries.add(
          CopyResultEntry(
            asset: asset,
            outcome: resolved == desired
                ? CopyOutcome.copied
                : CopyOutcome.renamed,
            destinationPath: resolved,
          ),
        );
        continue;
      }

      final source = File(asset.path);
      if (!source.existsSync()) {
        entries.add(
          CopyResultEntry(
            asset: asset,
            outcome: CopyOutcome.skippedMissingSource,
            detail: 'Source file no longer exists.',
          ),
        );
        continue;
      }
      final desired = '$target${Platform.pathSeparator}${asset.name}';
      final resolved = resolveNonCollidingPath(desired);
      await source.copy(resolved);
      entries.add(
        CopyResultEntry(
          asset: asset,
          outcome: resolved == desired
              ? CopyOutcome.copied
              : CopyOutcome.renamed,
          destinationPath: resolved,
        ),
      );
    } catch (error) {
      // One unwritable file must not end the batch.
      entries.add(
        CopyResultEntry(
          asset: asset,
          outcome: CopyOutcome.failed,
          detail: error.toString(),
        ),
      );
    }
  }
  return CopyReport(entries);
}

String safeZipEntryRelativePath(
  String entryPath, {
  required String fallbackName,
}) {
  String cleanSegment(String segment) {
    final sanitized = segment.replaceAll(RegExp(r'[<>:"|?*]'), '_').trim();
    if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
      return '';
    }
    return sanitized;
  }

  final normalized = entryPath.replaceAll('\\', '/').trim();
  final parts = <String>[];
  for (final raw in normalized.split('/')) {
    if (raw.isEmpty || raw == '.') continue;
    if (raw == '..') {
      if (parts.isNotEmpty) {
        parts.removeLast();
      }
      continue;
    }
    final cleaned = cleanSegment(raw);
    if (cleaned.isNotEmpty) {
      parts.add(cleaned);
    }
  }

  if (parts.isEmpty) {
    final fallback = cleanSegment(fallbackName);
    return fallback.isEmpty ? 'asset.bin' : fallback;
  }
  return parts.join('/');
}

class ZipAssetScanResult {
  const ZipAssetScanResult({
    required this.assets,
    required this.skippedUnsupported,
    required this.skippedBinaryObj,
    required this.entriesInspected,
  });

  final List<AssetItem> assets;
  final int skippedUnsupported;
  final int skippedBinaryObj;
  final int entriesInspected;
}

List<String> inferTags(
  String name,
  String relativePath,
  String type,
  String ext,
) {
  final words = '$name $relativePath'
      .toLowerCase()
      .replaceAll(RegExp(r'\.[^.]+$'), '')
      .split(RegExp(r'[^a-z0-9]+'))
      .where(
        (word) =>
            word.length > 2 &&
            !{
              'assets',
              'models',
              'images',
              'audio',
              'music',
              'textures',
            }.contains(word),
      );
  return {type, ext, ...words.take(8)}.toList();
}

/// Whether two assets live in the same archive, or under the same scan root.
///
/// The bound on "nearby": inside one pack the art is one set, across packs it
/// is a coincidence of naming.
bool _shareARoot(AssetItem a, AssetItem b) {
  final zipA = parseZipVirtualPath(a.path);
  final zipB = parseZipVirtualPath(b.path);
  if (zipA != null || zipB != null) {
    if (zipA == null || zipB == null) return false;
    return normalizePathKey(zipA.zipPath) == normalizePathKey(zipB.zipPath);
  }
  return normalizePathKey(a.sourceRoot) == normalizePathKey(b.sourceRoot);
}

/// The framing a mesh was fitted with, from wherever it was recorded.
///
/// Skinned meshes have carried it on their skin since skinning was added;
/// every mesh carries it directly now. Preferring the direct field means a
/// character and its hat are read the same way.
MeshFraming? framingOf(MeshModel mesh) {
  final direct = mesh.framing;
  if (direct != null) return direct;
  final skin = mesh.skin;
  if (skin == null || skin.normalizeScale <= 0) return null;
  return MeshFraming(center: skin.normalizeCenter, scale: skin.normalizeScale);
}

/// A character wearing a piece of kit, as a single mesh.
///
/// The whole of the placement is three steps: undo the attachment's framing to
/// get back the coordinates it was authored in, carry those through the bone's
/// rest transform, and apply the character's framing so the result lands in
/// the same box the character is drawn in. Nothing is scaled to fit and
/// nothing is guessed -- the artist built the helmet at the head joint's
/// origin at the character's own scale, and this is only putting it back.
///
/// Returns null when a step is missing rather than placing the piece badly: no
/// skeleton, no rest pose, no bone by that name, or a mesh imported before the
/// importer recorded its framing.
MeshModel? attachToCharacter({
  required MeshModel character,
  required MeshModel attachment,
  required String boneName,
  bool alongBone = false,
}) {
  final skeleton = character.skeleton;
  final rest = skeleton?.rest ?? skeleton?.positions.firstOrNull;
  if (skeleton == null || rest == null) return null;
  final bone = skeleton.indexOfBone(boneName);
  if (bone < 0) return null;

  final characterFraming = framingOf(character);
  final attachmentFraming = framingOf(attachment);
  if (characterFraming == null || attachmentFraming == null) return null;
  if (attachment.vertices.isEmpty || attachment.faces.isEmpty) return null;

  // Only the bone's *position* is used. Synty authors a piece hanging the
  // way it hangs on the character -- a cape points down in its own file --
  // and expects to be dropped at the socket with its orientation kept. The
  // rig's bone axes are no help here: Head happens to be the identity on
  // these characters, so a helmet came out right by luck, while Spine_03 is
  // cycled x->y->z and swung the cape out sideways. In bind pose the socket
  // is a place, not a direction.
  final socket = Vec3(rest[bone * 12 + 9], rest[bone * 12 + 10], rest[bone * 12 + 11]);

  // A held piece is turned so its +Y runs from the bone's parent out through
  // the bone -- along the forearm for a hand. The one exception to "position
  // only", and it still uses only positions; see [AttachPoint.held].
  Float32List? turn;
  final parent = skeleton.bones[bone].parent;
  if (alongBone && parent >= 0 && parent < skeleton.bones.length) {
    turn = _rotationTakingYTo(
      Vec3(
        socket.x - rest[parent * 12 + 9],
        socket.y - rest[parent * 12 + 10],
        socket.z - rest[parent * 12 + 11],
      ),
    );
  }

  final placed = <Vec3>[];
  for (final vertex in attachment.vertices) {
    var original = attachmentFraming.toOriginal(vertex);
    if (turn != null) original = _rotate(turn, original);
    placed.add(
      characterFraming.toEmitted(
        Vec3(
          original.x + socket.x,
          original.y + socket.y,
          original.z + socket.z,
        ),
      ),
    );
  }

  final vertexOffset = character.vertices.length;
  final materialOffset = character.materials.length;
  final objectOffset = character.objectNames.length;
  return MeshModel(
    name: character.name,
    vertices: [...character.vertices, ...placed],
    faces: [
      ...character.faces,
      for (final face in attachment.faces)
        MeshFace(
          [for (final index in face.indices) index + vertexOffset],
          face.materialIndex + materialOffset,
          face.uvs,
          face.uvSets,
          face.objectIndex + objectOffset,
        ),
    ],
    materials: [...character.materials, ...attachment.materials],
    objectNames: [...character.objectNames, ...attachment.objectNames],
    textureFiles: character.textureFiles,
    // Colours multiply the surface, so a mesh that has none has to be padded
    // with white rather than left short: a ragged list would tint the wrong
    // vertices. If the character has none, neither does the result.
    vertexColors: character.vertexColors.isEmpty
        ? const []
        : [
            ...character.vertexColors,
            for (var i = 0; i < placed.length; i += 1)
              (i < attachment.vertexColors.length
                  ? attachment.vertexColors[i]
                  : const Color(0xffffffff)),
          ],
    kind: character.kind,
    skeleton: skeleton,
    skin: _skinWithAttachment(
      character.skin,
      skeleton: skeleton,
      rest: rest,
      bone: bone,
      framing: characterFraming,
      vertexCount: placed.length,
    ),
    framing: character.framing,
  );
}

/// A column-major 3x3 turning the +Y axis onto [direction], or null when the
/// direction is too short to have one.
///
/// Rodrigues' formula about the axis Y x d. When d is already +Y there is
/// nothing to do; when it is -Y any half turn will do and the one about X is
/// taken.
Float32List? _rotationTakingYTo(Vec3 direction) {
  final length = math.sqrt(
    direction.x * direction.x +
        direction.y * direction.y +
        direction.z * direction.z,
  );
  if (length < 1e-9) return null;
  final dx = direction.x / length;
  final dy = direction.y / length;
  final dz = direction.z / length;
  // axis = Y x d = (dz, 0, -dx); cos = dy.
  final ax = dz, az = -dx;
  final sinAngle = math.sqrt(ax * ax + az * az);
  final cosAngle = dy;
  if (sinAngle < 1e-9) {
    if (cosAngle > 0) return null;
    return Float32List.fromList([1, 0, 0, 0, -1, 0, 0, 0, -1]);
  }
  final kx = ax / sinAngle, kz = az / sinAngle;
  final t = 1 - cosAngle;
  // R = I + sin K + (1 - cos) K^2 with K the cross-product matrix of (kx,0,kz).
  return Float32List.fromList([
    1 + t * (kx * kx - 1), sinAngle * kz, t * kx * kz,
    -sinAngle * kz, 1 - t, sinAngle * kx,
    t * kx * kz, -sinAngle * kx, 1 + t * (kz * kz - 1),
  ]);
}

Vec3 _rotate(Float32List m, Vec3 v) => Vec3(
  m[0] * v.x + m[3] * v.y + m[6] * v.z,
  m[1] * v.x + m[4] * v.y + m[7] * v.z,
  m[2] * v.x + m[5] * v.y + m[8] * v.z,
);

/// The character's skin with every new vertex weighted wholly to one bone.
///
/// This is what makes a worn piece move with the animation: the skinning
/// loop treats it like any other part of the body, and because posing is
/// relative to the bone's rest transform, however the piece was placed at
/// rest is where it stays until the bone turns. A bone nothing on the body
/// was weighted to -- the jaw, often -- is added with a bind matrix built
/// from its rest pose, which is what the importer would have written for it.
SkinBinding? _skinWithAttachment(
  SkinBinding? skin, {
  required SkeletonAnimation skeleton,
  required Float32List rest,
  required int bone,
  required MeshFraming framing,
  required int vertexCount,
}) {
  if (skin == null) return null;
  final boneName = skeleton.bones[bone].name;
  final bonePath = skeleton.bones[bone].path;

  var skinBone = -1;
  for (var i = 0; i < skin.boneNames.length; i += 1) {
    final path = i < skin.bonePaths.length ? skin.bonePaths[i] : '';
    if (path.isNotEmpty && normalizeBonePath(path) == normalizeBonePath(bonePath)) {
      skinBone = i;
      break;
    }
  }
  if (skinBone < 0) {
    for (var i = 0; i < skin.boneNames.length; i += 1) {
      if (skin.boneNames[i] == boneName) {
        skinBone = i;
        break;
      }
    }
  }

  var names = skin.boneNames;
  var paths = skin.bonePaths;
  var bindInverse = skin.bindInverse;
  if (skinBone < 0) {
    // bindInverse takes an emitted vertex into bone space at the bind pose:
    // undo the framing, then undo the bone's rest world transform.
    final restInverse = Float32List(12);
    if (!invertMatrix(rest, bone * 12, restInverse, 0)) return skin;
    final denormalize = Float32List.fromList([
      1 / framing.scale, 0, 0,
      0, 1 / framing.scale, 0,
      0, 0, 1 / framing.scale,
      framing.center.x, framing.center.y, framing.center.z,
    ]);
    final combined = Float32List(12);
    multiplyMatrices(restInverse, 0, denormalize, 0, combined, 0);

    skinBone = skin.boneNames.length;
    names = [...skin.boneNames, boneName];
    paths = [
      ...skin.bonePaths,
      for (var i = skin.bonePaths.length; i < skin.boneNames.length; i += 1) '',
      bonePath,
    ];
    bindInverse = Float32List(skin.bindInverse.length + 12)
      ..setAll(0, skin.bindInverse)
      ..setAll(skin.bindInverse.length, combined);
  }

  // One influence block per new vertex, wholly on the socket bone.
  final blocks = skin.influences.length ~/ 8;
  final influences = Float32List(skin.influences.length + vertexCount * 8)
    ..setAll(0, skin.influences);
  final vertexSkin = Int32List(skin.vertexSkin.length + vertexCount)
    ..setAll(0, skin.vertexSkin);
  for (var i = 0; i < vertexCount; i += 1) {
    final base = (blocks + i) * 8;
    influences[base] = skinBone.toDouble();
    influences[base + 1] = 1;
    vertexSkin[skin.vertexSkin.length + i] = blocks + i;
  }

  return SkinBinding(
    boneNames: names,
    bonePaths: paths,
    bindInverse: bindInverse,
    influences: influences,
    vertexSkin: vertexSkin,
    normalizeCenter: skin.normalizeCenter,
    normalizeScale: skin.normalizeScale,
  );
}

/// A character with everything in [wornPaths] put on it, in that order.
///
/// Shared by the model preview and the animation preview so the character
/// animates wearing exactly what it was dressed in. A piece that cannot be
/// read, or that this rig has no bone for, is skipped rather than allowed to
/// fail the whole character.
Future<MeshModel> dressCharacter(
  MeshModel character, {
  required Iterable<String> wornPaths,
  required List<AssetItem> allAssets,
}) async {
  final skeleton = character.skeleton;
  if (skeleton == null) return character;

  var dressed = character;
  for (final path in wornPaths) {
    AssetItem? asset;
    for (final candidate in allAssets) {
      if (candidate.path == path) {
        asset = candidate;
        break;
      }
    }
    if (asset == null) continue;
    final bone = attachmentBoneFor(
      attachmentName: asset.name,
      skeleton: skeleton,
    );
    if (bone == null) continue;
    try {
      final piece = await MeshLoadCache.load(asset, allAssets: allAssets);
      dressed =
          attachToCharacter(
            character: dressed,
            attachment: piece,
            boneName: bone,
            alongBone: attachPointFor(asset.name)?.held ?? false,
          ) ??
          dressed;
    } catch (error) {
      fbxLog('Could not put on ${asset.name}: $error');
    }
  }
  return dressed;
}

/// Where on a body a piece of kit belongs, and which bone holds it there.
///
/// Unlike every other question this app asks about a rig, this one *is*
/// answered by the name. An attachment FBX records no attach point: a helmet
/// is a bare mesh sitting at the origin with no skeleton, no socket and no
/// metadata saying what it goes on. The only thing that says "helmet" is the
/// word "Helmet". So the guessing is gathered here, in one table, rather than
/// spread through the code pretending to be inference.
///
/// The bone lists are in order of preference and the first one the character
/// actually has wins. Sidekick rigs name their own sockets -- `headAttach`,
/// `faceAttach`, `backAttach`, `shoulderAttach_l` -- which is Synty telling us
/// the answer outright; Polygon has no sockets, so the anatomical bone is used
/// instead.
class AttachPoint {
  const AttachPoint({
    required this.name,
    required this.keywords,
    required this.polygon,
    required this.sidekick,
    required this.unreal,
    this.held = false,
  });

  /// What this point is called in the UI.
  final String name;

  /// Words in an attachment's file name that put it here.
  final List<String> keywords;

  /// Whether a piece here is held rather than worn.
  ///
  /// Worn pieces keep the orientation they were authored in: a cape hangs
  /// down in its file and hangs down on the body. Held pieces do not -- every
  /// weapon and tool in these packs stands on its grip with the business end
  /// along +Y, so dropped at the hand unturned a sword stands straight up out
  /// of the fist and, in a T-pose, pokes past the head. A held piece is turned
  /// so its +Y runs along the arm, from the elbow out through the hand, which
  /// is where a straight wrist points it. Positions only, so it is the same
  /// answer on every rig.
  final bool held;

  final List<String> polygon;
  final List<String> sidekick;
  final List<String> unreal;

  List<String> bonesFor(RigFamily family) => switch (family) {
    RigFamily.polygon => polygon,
    RigFamily.sidekick => sidekick,
    RigFamily.unreal => unreal,
    // A rig with no name has no table of attachment bones either. Naming one
    // would be guessing at a hierarchy nobody has read.
    RigFamily.other => const [],
    RigFamily.none => const [],
  };
}

/// Ordered: the first point whose keyword appears wins, so narrower words come
/// first. `Dwarf_Beard_Attach_01` has to reach the face and not the head, and
/// `Hair_Beard_01` names both.
const attachPoints = <AttachPoint>[
  AttachPoint(
    name: 'Face',
    keywords: [
      'beard',
      'moustache',
      'mustache',
      'goatee',
      'sideburn',
      'faceplate',
      'gasmask',
      'facemask',
      'glasses',
      'eyepatch',
      'monocle',
      'mask',
      'jaw',
      'teeth',
      'tusk',
    ],
    polygon: ['Jaw', 'Head'],
    sidekick: ['faceAttach', 'jaw', 'head'],
    unreal: ['jaw', 'head'],
  ),
  AttachPoint(
    name: 'Head',
    keywords: [
      'helmet',
      'helm',
      'hat',
      'hood',
      'crown',
      'tiara',
      'circlet',
      'headband',
      'bandana',
      'hair',
      'wig',
      'horn',
      'antler',
      'ear',
      'head',
    ],
    polygon: ['Head', 'Neck'],
    sidekick: ['headAttach', 'head'],
    unreal: ['head'],
  ),
  AttachPoint(
    name: 'Back',
    keywords: [
      'cape',
      'cloak',
      'backpack',
      'rucksack',
      'quiver',
      'scabbard',
      'sheath',
      'banner',
      'wing',
      'jetpack',
      'gasbag',
      'back',
    ],
    polygon: ['Spine_03', 'Spine_02'],
    sidekick: ['backAttach', 'spine_03'],
    unreal: ['spine_03'],
  ),
  AttachPoint(
    name: 'Shoulder',
    keywords: ['shoulder', 'pauldron', 'epaulette', 'epaulet', 'spaulder'],
    polygon: ['Shoulder_R', 'Shoulder_L', 'Clavicle_R'],
    sidekick: ['shoulderAttach_r', 'shoulderAttach_l'],
    unreal: ['upperarm_r', 'upperarm_l'],
  ),
  AttachPoint(
    name: 'Elbow',
    keywords: ['elbow', 'bracer', 'vambrace'],
    polygon: ['Elbow_R', 'Elbow_L'],
    sidekick: ['elbowAttach_r', 'elbowAttach_l'],
    unreal: ['lowerarm_r', 'lowerarm_l'],
  ),
  AttachPoint(
    name: 'Knee',
    keywords: ['knee', 'greave', 'kneepad'],
    polygon: ['LowerLeg_R', 'LowerLeg_L'],
    sidekick: ['kneeAttach_r', 'kneeAttach_l'],
    unreal: ['calf_r', 'calf_l'],
  ),
  AttachPoint(
    name: 'Hip',
    keywords: ['belt', 'holster', 'pouch', 'skirt', 'tail', 'hip', 'waist'],
    polygon: ['Hips', 'Spine_01'],
    sidekick: ['hipAttachFront', 'hipAttachBack', 'pelvis'],
    unreal: ['pelvis'],
  ),
  AttachPoint(
    name: 'Hand',
    keywords: [
      'sword',
      'axe',
      'shield',
      'staff',
      'wand',
      'bow',
      'gun',
      'rifle',
      'pistol',
      'torch',
      'lantern',
      'hammer',
      'spear',
      'weapon',
    ],
    polygon: ['Hand_R', 'Hand_L'],
    sidekick: ['prop_r', 'hand_r'],
    unreal: ['hand_r'],
    held: true,
  ),
];

/// The attach point an attachment's name puts it at, or null.
///
/// Whole words only. Matching substrings looked equivalent and was not: `cape`
/// contains `cap`, so every cloak in the library went on a head, and `prop`
/// is inside nothing but is itself the name of half a pack's scenery. Names
/// here are underscore-separated, so splitting on punctuation recovers the
/// words the artist actually wrote.
AttachPoint? attachPointFor(String attachmentName) {
  final tokens = <String>{};
  for (final raw in attachmentName.toLowerCase().split(RegExp(r'[^a-z0-9]+'))) {
    if (raw.isEmpty) continue;
    tokens.add(raw);
    // `Helmet01` is one word to a splitter and two to a person.
    final unnumbered = raw.replaceFirst(RegExp(r'[0-9]+$'), '');
    if (unnumbered.isNotEmpty) tokens.add(unnumbered);
  }
  for (final point in attachPoints) {
    for (final keyword in point.keywords) {
      if (tokens.contains(keyword)) return point;
    }
  }
  return null;
}

/// The bone of [skeleton] an attachment named [attachmentName] belongs on.
///
/// Returns null when nothing in the name places it, or when the rig has none
/// of the bones that point uses -- both of which are honest answers, and both
/// of which leave the piece unattached rather than stuck somewhere wrong.
String? attachmentBoneFor({
  required String attachmentName,
  required SkeletonAnimation skeleton,
}) {
  final point = attachPointFor(attachmentName);
  if (point == null) return null;

  final family = rigFamilyOfSkeleton(skeleton);
  final wanted = point.bonesFor(family);
  if (wanted.isEmpty) return null;

  // A name that picks a side gets that side, whichever way the table is
  // ordered: `Shoulder_L` must not land on the right shoulder just because
  // the right is listed first.
  final side = _sideOf(attachmentName);
  if (side != null) {
    for (final bone in wanted) {
      if (_sideOf(bone) != side) continue;
      final index = skeleton.indexOfBone(bone);
      if (index >= 0) return skeleton.bones[index].name;
    }
  }
  for (final bone in wanted) {
    final index = skeleton.indexOfBone(bone);
    if (index >= 0) return skeleton.bones[index].name;
  }
  return null;
}

/// 'l' or 'r' when a name commits to a side, else null.
String? _sideOf(String name) {
  final lower = name.toLowerCase();
  if (RegExp(r'(^|[_\- ])(l|left)([_\- .]|$)').hasMatch(lower)) return 'l';
  if (RegExp(r'(^|[_\- ])(r|right)([_\- .]|$)').hasMatch(lower)) return 'r';
  return null;
}

/// Models in a character's own pack that look like kit rather than characters.
///
/// Two signals, both from the file's name or its folder, because there is
/// nothing else: the pack puts them under an `Attachments` folder or says
/// `Attach` in the name, or the name contains a word from [attachPoints].
/// Anything already known to have a rig of its own is excluded -- that is a
/// character, not a hat -- and so is the character being dressed.
List<AssetItem> findAttachmentCandidates({
  required AssetItem character,
  required List<AssetItem> allAssets,
}) {
  final container = assetContainerKey(character);
  final found = <AssetItem>[];
  for (final asset in allAssets) {
    if (asset.effectiveType != 'model') continue;
    // FBX only. These packs ship an OBJ twin of every piece, and it is a
    // trap: the OBJ is in centimetres with nothing in the file to say so,
    // where the FBX carries its units, so the same helmet would come out a
    // hundred times too big. Listing both also put two identical chips in
    // the panel, one of which silently did nothing.
    if (asset.ext != 'fbx') continue;
    if (normalizePathKey(asset.path) == normalizePathKey(character.path)) {
      continue;
    }
    if (assetContainerKey(asset) != container) continue;
    // A rigged model is another character. An unprobed one is still a
    // candidate: its name has to carry the day either way.
    final rig = asset.rigFamily;
    if (rig != null && rig != RigFamily.none.name) continue;

    final lower = asset.path.toLowerCase().replaceAll(pathKeySeparator, '/');
    final looksLikeKit =
        lower.contains('attach') || attachPointFor(asset.name) != null;
    if (!looksLikeKit) continue;
    found.add(asset);
  }
  found.sort(
    (a, b) => normalizePathKey(a.path).compareTo(normalizePathKey(b.path)),
  );
  return found;
}

/// How much of the model a material must cover to count as a whole body.
const stackedVariantCoverage = 0.7;

/// How many whole-body materials make a file a stack rather than a model.
///
/// Two could be a model and its separately-materialled interior. Three is a
/// pattern.
const stackedVariantMinimum = 3;

/// Whether this file is several complete models sharing one origin.
///
/// Some packs ship a character sheet rather than a character:
/// `Characters.fbx` in Dungeon Realms holds eleven whole bodies standing in
/// the same place, one material each, and `SimplePeople3.fbx` does the same
/// with twelve. Drawn together they interpenetrate and read as a mess of
/// z-fighting, which is what "renders weird" means for these files.
///
/// The test is spatial, not nominal: a material that covers the model's full
/// width and height is not a part of it, it is another copy of it. Parts fail
/// this -- a roof, a hat, a pair of eyes each occupy their own corner -- so a
/// normal multi-material model is left alone.
bool materialsAreStackedVariants(MeshModel mesh) => _wholeBodyGroups(
      mesh,
      mesh.materials.length,
      (face) => face.materialIndex,
    ) >=
    stackedVariantMinimum;

/// Whether this file's nodes are several complete models sharing one origin.
///
/// The same test as [materialsAreStackedVariants] along the other seam. It is
/// the one that holds up: Ancient Empire's `characters.fbx` has eleven bodies
/// and *one* material, and Battle Royale's has twenty-one bodies in five, so
/// by material neither comes apart at all. By node, every sheet does.
bool objectsAreStackedVariants(MeshModel mesh) => _wholeBodyGroups(
      mesh,
      mesh.objectNames.length,
      (face) => face.objectIndex,
    ) >=
    stackedVariantMinimum;

/// How many of [count] groups each cover most of the model's width and height.
int _wholeBodyGroups(MeshModel mesh, int count, int Function(MeshFace) groupOf) {
  if (count < stackedVariantMinimum) return 0;
  if (mesh.vertices.isEmpty || mesh.faces.isEmpty) return 0;

  var modelMinX = double.infinity, modelMaxX = double.negativeInfinity;
  var modelMinY = double.infinity, modelMaxY = double.negativeInfinity;
  for (final vertex in mesh.vertices) {
    if (vertex.x < modelMinX) modelMinX = vertex.x;
    if (vertex.x > modelMaxX) modelMaxX = vertex.x;
    if (vertex.y < modelMinY) modelMinY = vertex.y;
    if (vertex.y > modelMaxY) modelMaxY = vertex.y;
  }
  final modelWidth = modelMaxX - modelMinX;
  final modelHeight = modelMaxY - modelMinY;
  if (modelWidth <= 1e-6 || modelHeight <= 1e-6) return 0;

  final minX = List<double>.filled(count, double.infinity);
  final maxX = List<double>.filled(count, double.negativeInfinity);
  final minY = List<double>.filled(count, double.infinity);
  final maxY = List<double>.filled(count, double.negativeInfinity);
  for (final face in mesh.faces) {
    final m = groupOf(face);
    if (m < 0 || m >= count) continue;
    for (final index in face.indices) {
      if (index < 0 || index >= mesh.vertices.length) continue;
      final vertex = mesh.vertices[index];
      if (vertex.x < minX[m]) minX[m] = vertex.x;
      if (vertex.x > maxX[m]) maxX[m] = vertex.x;
      if (vertex.y < minY[m]) minY[m] = vertex.y;
      if (vertex.y > maxY[m]) maxY[m] = vertex.y;
    }
  }

  var wholeBodies = 0;
  for (var m = 0; m < count; m += 1) {
    if (minX[m] > maxX[m]) continue;
    final coversWidth = (maxX[m] - minX[m]) / modelWidth;
    final coversHeight = (maxY[m] - minY[m]) / modelHeight;
    if (coversWidth >= stackedVariantCoverage &&
        coversHeight >= stackedVariantCoverage) {
      wholeBodies += 1;
    }
  }
  return wholeBodies;
}

/// How much of the smaller part must lie inside the larger, measured on the
/// tightest of the three axes, for two parts to count as occupying one place.
const slotVariantOverlap = 0.5;

/// How many of a name family's pairs must occupy one place before the family
/// is a slot rather than a row of separate parts.
const slotVariantAgreement = 0.5;

/// How many slots make a file a kit rather than a model that repeats a part.
const modularKitMinimumSlots = 3;

/// One interchangeable position on a modular model, and everything that fits.
///
/// `geo_c_head_01` through `_08` are eight heads for one neck; drawn together
/// they interpenetrate. The slot holds all eight and the viewer draws one.
class ObjectSlot {
  const ObjectSlot({required this.key, required this.objects});

  /// The shared part of the members' names, lowercased.
  final String key;

  /// Indices into [MeshModel.objectNames], in the order the file lists them.
  final List<int> objects;
}

/// The part of [name] that its numbered variants share.
///
/// Everything up to the last all-digit token: `geo_l_shoulder_armor_07` and
/// `geo_l_shoulder_armor_07_energyShields` both reduce to
/// `geo_l_shoulder_armor`, and `SM_Mech_Cockpit_01_Monitor_04` keeps the `01`
/// that belongs to the cockpit rather than the monitor.
String objectSlotFamily(String name) {
  final lower = name.toLowerCase();
  final tokens = lower.split('_');
  var last = -1;
  for (var i = 0; i < tokens.length; i += 1) {
    final token = tokens[i];
    if (token.isEmpty) continue;
    var digits = true;
    for (final unit in token.codeUnits) {
      if (unit < 0x30 || unit > 0x39) {
        digits = false;
        break;
      }
    }
    if (digits) last = i;
  }
  // A name that is nothing but a number, or whose only number leads it, has
  // no family to belong to.
  if (last <= 0) return lower;
  return tokens.sublist(0, last).join('_');
}

/// A label for a slot, with the modelling prefixes and the side letter spelled
/// out. Same spirit as [attachmentDisplayName]: drop what every name carries.
String slotDisplayName(String key) {
  const boilerplate = {'geo', 'sm', 'sk', 'mesh'};
  final words = <String>[];
  for (final token in key.split('_')) {
    if (token.isEmpty) continue;
    if (boilerplate.contains(token)) continue;
    // The l/r/c convention these rigs use for sides, as read by [_sideOf].
    if (token == 'l') {
      words.add('left');
    } else if (token == 'r') {
      words.add('right');
    } else if (token == 'c') {
      // Centre, which needs no saying.
      continue;
    } else {
      words.add(token);
    }
  }
  return words.isEmpty ? key : words.join(' ');
}

/// What distinguishes one variant of a slot from the others.
///
/// The tail of the object's name past the part its siblings share, so a slot
/// reads `01 02 03 ... 07 energyShields 08 heavy` rather than eight numbers
/// with the interesting ones indistinguishable.
String slotVariantLabel({required String key, required String objectName}) {
  var rest = objectName;
  if (objectName.toLowerCase().startsWith(key)) {
    rest = objectName.substring(key.length);
  }
  final words = rest
      .split(RegExp(r'[^A-Za-z0-9]+'))
      .where((word) => word.isNotEmpty);
  return words.isEmpty ? objectName : words.join(' ');
}

/// The interchangeable slots of [mesh], in the order the file lists them.
///
/// Name families alone will not do this: `geo_l_index_01..03` are the three
/// segments of a finger and `geo_c_head_01..08` are eight whole heads, and
/// nothing in the names tells them apart. So the test is spatial, the same
/// way [objectsAreStackedVariants] is: variants of one slot all contain the
/// joint they hang from, so their boxes overlap each other, while a row of
/// separate parts is laid out end to end and barely touches.
///
/// Measured over pairs rather than against the family's full extent, because
/// variants differ wildly in size -- a stub cannon and a long one share a
/// socket, and neither fills the box the pair of them spans.
List<ObjectSlot> objectSlotsOf(MeshModel mesh) {
  final count = mesh.objectNames.length;
  if (count < 2 || mesh.faces.isEmpty || mesh.vertices.isEmpty) {
    return const [];
  }

  final minX = List<double>.filled(count, double.infinity);
  final maxX = List<double>.filled(count, double.negativeInfinity);
  final minY = List<double>.filled(count, double.infinity);
  final maxY = List<double>.filled(count, double.negativeInfinity);
  final minZ = List<double>.filled(count, double.infinity);
  final maxZ = List<double>.filled(count, double.negativeInfinity);
  for (final face in mesh.faces) {
    final object = face.objectIndex;
    if (object < 0 || object >= count) continue;
    for (final index in face.indices) {
      if (index < 0 || index >= mesh.vertices.length) continue;
      final vertex = mesh.vertices[index];
      if (vertex.x < minX[object]) minX[object] = vertex.x;
      if (vertex.x > maxX[object]) maxX[object] = vertex.x;
      if (vertex.y < minY[object]) minY[object] = vertex.y;
      if (vertex.y > maxY[object]) maxY[object] = vertex.y;
      if (vertex.z < minZ[object]) minZ[object] = vertex.z;
      if (vertex.z > maxZ[object]) maxZ[object] = vertex.z;
    }
  }

  /// How much of the smaller box lies inside the larger, on its worst axis.
  double sharedPlace(int a, int b) {
    var worst = 1.0;
    for (var axis = 0; axis < 3; axis += 1) {
      final lowA = switch (axis) { 0 => minX[a], 1 => minY[a], _ => minZ[a] };
      final highA = switch (axis) { 0 => maxX[a], 1 => maxY[a], _ => maxZ[a] };
      final lowB = switch (axis) { 0 => minX[b], 1 => minY[b], _ => minZ[b] };
      final highB = switch (axis) { 0 => maxX[b], 1 => maxY[b], _ => maxZ[b] };
      final smaller = math.min(highA - lowA, highB - lowB);
      // A part flat on this axis says nothing about it either way.
      if (smaller <= 1e-6) continue;
      final shared = math.min(highA, highB) - math.max(lowA, lowB);
      final fraction = shared <= 0 ? 0.0 : shared / smaller;
      if (fraction < worst) worst = fraction;
    }
    return worst;
  }

  final families = <String, List<int>>{};
  final order = <String>[];
  for (var i = 0; i < count; i += 1) {
    // An object no face refers to has no box and nothing to compare.
    if (minX[i] > maxX[i]) continue;
    final key = objectSlotFamily(mesh.objectNames[i]);
    final members = families.putIfAbsent(key, () {
      order.add(key);
      return <int>[];
    });
    members.add(i);
  }

  final slots = <ObjectSlot>[];
  for (final key in order) {
    final members = families[key]!;
    if (members.length < 2) continue;
    var together = 0;
    var pairs = 0;
    for (var i = 0; i < members.length; i += 1) {
      for (var j = i + 1; j < members.length; j += 1) {
        pairs += 1;
        if (sharedPlace(members[i], members[j]) >= slotVariantOverlap) {
          together += 1;
        }
      }
    }
    if (together > pairs * slotVariantAgreement) {
      slots.add(ObjectSlot(key: key, objects: members));
    }
  }
  return slots;
}

/// Whether [mesh] is a modular kit: one model with interchangeable parts.
///
/// A character sheet passes the slot test too -- eleven bodies in one file are
/// eleven variants of one slot -- but it is not a kit, and the viewer already
/// takes it apart one body at a time. What makes a kit is slots in different
/// places that assemble into a single model, so a file whose nodes are whole
/// bodies is excluded before anything else is asked.
bool modelIsModularKit(MeshModel mesh) =>
    !objectsAreStackedVariants(mesh) &&
    objectSlotsOf(mesh).length >= modularKitMinimumSlots;

/// Hiding every member of every slot but the chosen one.
///
/// [choice] runs parallel to [slots]: an index into that slot's objects, or
/// [slotChoiceNone] to leave the slot empty. Objects in no slot are the
/// chassis and are never hidden.
Uint8List hiddenObjectsFor({
  required int objectCount,
  required List<ObjectSlot> slots,
  required List<int> choice,
}) {
  final hidden = Uint8List(objectCount);
  for (var slot = 0; slot < slots.length; slot += 1) {
    final members = slots[slot].objects;
    final chosen = slot < choice.length ? choice[slot] : 0;
    for (var i = 0; i < members.length; i += 1) {
      if (i == chosen) continue;
      final object = members[i];
      if (object >= 0 && object < objectCount) hidden[object] = 1;
    }
  }
  return hidden;
}

/// An empty slot: no variant of it is drawn.
const slotChoiceNone = -1;

/// How many faces each node of the file contributes, so the overlay can say
/// how much of the model a slot choice is showing without walking the faces
/// again on every frame.
Int32List objectFaceCounts(MeshModel mesh) {
  final counts = Int32List(mesh.objectNames.length);
  for (final face in mesh.faces) {
    final object = face.objectIndex;
    if (object >= 0 && object < counts.length) counts[object] += 1;
  }
  return counts;
}

/// Distinguishes one visibility mask from another for the frame cache,
/// without turning 215 bytes into a string on every build.
int hiddenObjectsDigest(Uint8List? hidden) {
  if (hidden == null) return 0;
  var digest = 0x811c9dc5;
  for (var i = 0; i < hidden.length; i += 1) {
    if (hidden[i] == 0) continue;
    digest = ((digest ^ (i + 1)) * 0x01000193) & 0x3fffffff;
  }
  return digest;
}

/// How many looks the grid will draw at once.
///
/// Each cell decodes its own image and rasterises its own copy of the model,
/// so this is a real cost rather than a tidiness limit.
const maxTextureVariants = 12;

/// The interchangeable looks a model has, as texture assets.
///
/// A pack ships one atlas and several palette swaps of it, named by suffix: a
/// material asking for `PolygonAncientWorlds_Texture_01` is served by
/// `..._01_A`, `..._01_B` and `..._01_C`, each the same atlas in a different
/// colourway and each fitting this model's UVs exactly. Which is why a Synty
/// character can have one material and still have four looks -- the variants
/// are not in the file, they are beside it.
///
/// Found by stem: a candidate counts when its name, with exporter noise
/// stripped, is the requested name or extends it by a suffix. So `_01_A`
/// counts and `_02_A` does not, which is the difference between the swaps of
/// one atlas and every other atlas in the pack. The channel word has to agree
/// as well, or the normal and metallic maps of the same atlas would be offered
/// as colourways and render as noise.
///
/// Scoped to the model's own container, on the same reasoning as the relink:
/// inside one pack the art is one set, across packs a shared name is a
/// coincidence.
List<AssetItem> findTextureVariants({
  required MeshModel mesh,
  required AssetItem model,
  required List<AssetItem> allAssets,
}) {
  final stems = <String>{};
  for (final material in mesh.materials) {
    for (final reference in [
      ...material.textures,
      ...material.resolvedTextures,
    ]) {
      final stem = textureStemOf(reference);
      if (stem.isNotEmpty) stems.add(stem);
    }
  }
  if (stems.isEmpty) return const [];

  final container = assetContainerKey(model);
  final found = <String, AssetItem>{};
  for (final asset in allAssets) {
    if (!textureExts.contains(asset.ext)) continue;
    if (assetContainerKey(asset) != container) continue;
    final candidate = textureStemOf(asset.name);
    if (candidate.isEmpty) continue;
    for (final stem in stems) {
      if (!_stemsShareARoot(stem, candidate)) continue;
      if (!textureChannelsAgree(stem, candidate)) continue;
      found[normalizePathKey(asset.path)] = asset;
      break;
    }
  }

  final variants =
      found.values.toList()..sort(
        (a, b) => normalizePathKey(a.path).compareTo(normalizePathKey(b.path)),
      );
  return variants.length > maxTextureVariants
      ? variants.sublist(0, maxTextureVariants)
      : variants;
}

/// A texture reference reduced to a comparable name: no folder, no extension,
/// no exporter prefix or duplicate-copy suffix.
String textureStemOf(String reference) {
  final base = reference.split(_pathSeparatorPattern).last;
  return stripTextureNameNoise(base.replaceFirst(_extensionPattern, ''));
}

/// Whether one stem is the other, or the other plus a suffix.
///
/// Symmetric, because which of the two names is longer is not fixed: a
/// material may reference the atlas the artist worked in (`..._01`) while the
/// pack ships only its swaps (`..._01_A`), or reference a swap directly while
/// the pack also ships the plain atlas. The separator is required, so `_01`
/// does not swallow `_010`.
bool _stemsShareARoot(String stem, String candidate) {
  if (stem == candidate) return true;
  return candidate.startsWith('${stem}_') || stem.startsWith('${candidate}_');
}

int? _nearbyTexturesCatalogIdentity;
final Map<String, List<AssetItem>> _nearbyTexturesCache = {};

/// How many models' answers to keep. The viewer asks about one model, so a
/// single entry would do for it -- but [_validateModelTextures] asks about
/// every model it sweeps, and a one-entry cache would have each sweep evict
/// the answer the viewer is repainting from. A few hundred lists of
/// references cost almost nothing beside a catalog of this size.
const _nearbyTexturesCacheLimit = 256;

/// The textures that sit near a model, remembered between calls.
///
/// This is called from inside two `build` methods -- the viewer's texture
/// picker and the discovery panel -- and the viewport calls `setState` on
/// every pointer move while the camera is dragged. So the walk below ran once
/// per frame, over the whole catalog, and each surviving asset paid two regex
/// replaces in [parentPath].
///
/// It was tolerable at 221,183 assets and stopped being tolerable at 327,365,
/// of which 109,177 carry a texture extension and so get past the cheap
/// extension check. Nothing about the walk changed; the library grew 48%.
///
/// [byScan] forces the walk, so a test can hold the cache to the same answer.
List<AssetItem> findNearbyTextures(
  AssetItem model,
  List<AssetItem> allAssets, {
  bool byScan = false,
}) {
  if (byScan) return _nearbyTexturesByScan(model, allAssets);
  final identity = identityHashCode(allAssets) ^ allAssets.length;
  if (_nearbyTexturesCatalogIdentity != identity) {
    _nearbyTexturesCache.clear();
    _nearbyTexturesCatalogIdentity = identity;
  }
  // Keyed on the id rather than the item: a rescan hands out new AssetItem
  // objects for the same files, and that arrives here as a new catalog
  // identity, which clears the map above.
  final cached = _nearbyTexturesCache[model.id];
  if (cached != null) return cached;
  // Unmodifiable, because the list is now shared between every caller that
  // asks about this model. A caller that sorted or added to it would have
  // been editing the cache; this makes that a thrown error rather than a
  // wrong picker two frames later.
  final found = List<AssetItem>.unmodifiable(
    _nearbyTexturesByScan(model, allAssets),
  );
  if (_nearbyTexturesCache.length >= _nearbyTexturesCacheLimit) {
    _nearbyTexturesCache.clear();
  }
  _nearbyTexturesCache[model.id] = found;
  return found;
}

List<AssetItem> _nearbyTexturesByScan(
  AssetItem model,
  List<AssetItem> allAssets,
) {
  final modelDir = parentPath(model.path);
  final modelParent = parentPath(modelDir);
  final modelGrandParent = parentPath(modelParent);
  final nameTokens = model.name
      .toLowerCase()
      .replaceAll(RegExp(r'\.[^.]+$'), '')
      .split(RegExp(r'[^a-z0-9]+'))
      .where((token) => token.length > 2)
      .toSet();

  final candidates = allAssets.where((asset) {
    if (!textureExts.contains(asset.ext)) return false;
    final textureDir = parentPath(asset.path);
    if (textureDir == modelDir) return true;
    if (textureDir == '$modelParent${Platform.pathSeparator}Textures') {
      return true;
    }
    if (textureDir == '$modelGrandParent${Platform.pathSeparator}Textures') {
      return true;
    }

    // Any folder whose name says "texture", anywhere under the same root.
    // Matching the literal folder `Textures` missed `Demo_Textures`, which is
    // where the Synty animation pack keeps the only atlas its character has --
    // so the picker offered nothing for exactly the model that needed it.
    final directoryName = textureDir.split(RegExp(r'[\\/]')).last.toLowerCase();
    if (directoryName.contains('texture') && _shareARoot(model, asset)) {
      return true;
    }

    final lowerPath = asset.path.toLowerCase().replaceAll('\\', '/');
    if (lowerPath.contains('/textures/')) {
      final textureTokens = asset.name
          .toLowerCase()
          .split(RegExp(r'[^a-z0-9]+'))
          .toSet();
      return textureTokens.intersection(nameTokens).isNotEmpty;
    }
    return false;
  }).toList()..sort((a, b) => a.relativePath.compareTo(b.relativePath));
  return candidates;
}

String parentPath(String path) {
  final separator = Platform.pathSeparator;
  final normalized = path.replaceAll(RegExp(r'[\\/]'), separator);
  final index = normalized.lastIndexOf(separator);
  if (index <= 0) return normalized;
  return normalized.substring(0, index);
}

/// One unit of classification work: FBX assets that all live in the same
/// container, so a worker isolate opens that archive once for the whole chunk.
class FbxClassifyChunk {
  const FbxClassifyChunk({
    required this.helperPath,
    required this.containerPath,
    required this.assetIds,
    required this.assetPaths,
  });

  final String helperPath;

  /// The `.zip` these assets live in, or null for loose files on disk.
  final String? containerPath;
  final List<String> assetIds;
  final List<String> assetPaths;

  int get length => assetIds.length;
}

/// Classifies a chunk of FBX files. Runs in a worker isolate: reading and
/// inflating archive entries is real CPU work, and doing it on the UI isolate
/// is what made classification stutter.
///
/// Must stay a top-level function taking only sendable data.
Future<Map<String, String>> classifyFbxChunk(FbxClassifyChunk chunk) async {
  final kinds = <String, String>{};

  Archive? archive;
  InputFileStream? stream;
  if (chunk.containerPath != null) {
    try {
      final file = File(chunk.containerPath!);
      if (file.existsSync()) {
        // Opened once for the whole chunk; entries inflate individually off
        // the stream, so the worker's memory is one entry rather than one
        // archive. This used to skip any container over 128MB, which left
        // every FBX in it unclassified -- invisible to the character and
        // animation filters for as long as the catalog lived.
        stream = InputFileStream(chunk.containerPath!);
        archive = ZipDecoder().decodeStream(stream, verify: false);
      }
    } catch (_) {
      try {
        stream?.closeSync();
      } catch (_) {}
      stream = null;
      archive = null;
    }
  }

  for (var index = 0; index < chunk.assetIds.length; index += 1) {
    final assetId = chunk.assetIds[index];
    final assetPath = chunk.assetPaths[index];
    try {
      Uint8List? bytes;
      if (isZipVirtualPath(assetPath)) {
        final parsed = parseZipVirtualPath(assetPath);
        final entry = archive != null && parsed != null
            ? archive.findFile(parsed.entryPath)
            : null;
        if (entry == null || !entry.isFile) {
          kinds[assetId] = 'unreadable';
          continue;
        }
        bytes = archiveEntryBytes(entry);
      }

      final result = await runMeshImporter(
        chunk.helperPath,
        assetPath,
        inputBytes: bytes,
        probeOnly: true,
      );
      if (result.exitCode != 0) {
        // The helper ran and said no: that is a verdict about the file.
        kinds[assetId] = 'unreadable';
        continue;
      }
      final json = jsonDecode(result.stdout) as Map<String, dynamic>;
      final markers = ((json['rigMarkers'] as List<dynamic>?) ?? const []).map(
        (value) => value.toString(),
      );
      final boneNames = ((json['boneNames'] as List<dynamic>?) ?? const [])
          .map((value) => value.toString())
          .toList();
      final signature = rigSignatureOf(boneNames);
      kinds[assetId] = FbxClassification(
        kind: json['kind'] == 'animation' ? 'animation' : 'mesh',
        rig: rigFamilyFromMarkers(
          markers,
          // The probe prints this in both of its branches; a file it could
          // read but found no skeleton in reports zero, which is `none`.
          bones: (json['bones'] as num?)?.toInt() ?? 0,
        ).name,
        signature: signature.isEmpty ? null : signature,
        bones: boneNames,
      ).encode();
    } catch (error) {
      // Nothing was ever heard back, so nothing is known about this file.
      // Writing 'unreadable' here would bake our own failure into the catalog
      // as a verdict about someone's asset -- the mistake the chunk-level
      // handler in _runFbxClassification exists to avoid, and which lazy
      // classification makes permanent, since it skips anything that already
      // has a kind. Leaving it out means a later pass tries again.
      fbxLog('Probe failed for $assetPath: $error');
    }
  }
  try {
    stream?.closeSync();
  } catch (_) {}
  return kinds;
}

/// Hands a chunk to a worker isolate.
///
/// Must stay top-level. Building this closure inside a State method captures
/// the enclosing `this`, which drags the whole widget tree into the isolate
/// message and fails with "object is unsendable".
Future<Map<String, String>> runFbxClassifyChunk(FbxClassifyChunk chunk) {
  return Isolate.run(() => classifyFbxChunk(chunk));
}

/// Splits pending work into per-container chunks.
///
/// Grouping by container matters: a chunk spanning three archives would make
/// its worker open all three.
List<FbxClassifyChunk> buildFbxClassifyChunks({
  required List<AssetItem> assets,
  required String helperPath,
  int chunkSize = fbxClassifyChunkSize,
}) {
  final byContainer = <String?, List<AssetItem>>{};
  for (final asset in assets) {
    final container = isZipVirtualPath(asset.path)
        ? parseZipVirtualPath(asset.path)?.zipPath
        : null;
    (byContainer[container] ??= <AssetItem>[]).add(asset);
  }

  final chunks = <FbxClassifyChunk>[];
  for (final entry in byContainer.entries) {
    for (var start = 0; start < entry.value.length; start += chunkSize) {
      final slice = entry.value.sublist(
        start,
        math.min(start + chunkSize, entry.value.length),
      );
      chunks.add(
        FbxClassifyChunk(
          helperPath: helperPath,
          containerPath: entry.key,
          assetIds: [for (final asset in slice) asset.id],
          assetPaths: [for (final asset in slice) asset.path],
        ),
      );
    }
  }
  return chunks;
}

/// Asks the importer only what an FBX contains, skipping geometry extraction
/// and the JSON payload. Roughly 4x faster than a full import and returns tens
/// of bytes instead of megabytes, which is what makes classifying a whole
/// catalog viable.
///
/// A probe's verdict, and -- when there is not one -- why not.
///
/// 'unreadable' is both a real answer about a file and what every failure
/// collapsed to, so the two were indistinguishable. A probe that fell over
/// because the helper could not be spawned read exactly like a corrupt FBX,
/// which made a flaky failure say "expected animation, got unreadable" and
/// nothing more. [detail] is the difference.
class FbxProbeResult {
  const FbxProbeResult(this.kind, {this.detail = ''});

  /// 'mesh', 'animation' or 'unreadable' -- the values the catalog stores.
  final String kind;

  /// Empty when the probe reached a verdict; otherwise what went wrong.
  final String detail;

  @override
  String toString() => detail.isEmpty ? kind : "$kind ($detail)";
}

/// Returns 'mesh', 'animation', or 'unreadable'.
Future<String> probeFbxContentKind(AssetItem asset) async =>
    (await probeFbxContentKindDetailed(asset)).kind;

/// As [probeFbxContentKind], keeping the reason a probe reached no verdict.
Future<FbxProbeResult> probeFbxContentKindDetailed(AssetItem asset) async {
  if (asset.ext != 'fbx') return const FbxProbeResult('mesh');
  final helper = meshImporterPath();
  if (!File(helper).existsSync()) {
    return FbxProbeResult('unreadable', detail: 'no helper at $helper');
  }
  try {
    final bytes = isZipVirtualPath(asset.path)
        ? await readZipVirtualAssetBytesByPath(asset.path)
        : null;
    if (isZipVirtualPath(asset.path) && (bytes == null || bytes.isEmpty)) {
      return const FbxProbeResult('unreadable',
          detail: 'no bytes for the archive entry');
    }
    final result = await runMeshImporter(
      helper,
      asset.path,
      inputBytes: bytes,
      probeOnly: true,
    );
    if (result.exitCode != 0) {
      return FbxProbeResult('unreadable',
          detail: 'exit ${result.exitCode}: ${_firstLine(result.stderr)}');
    }
    final json = jsonDecode(result.stdout) as Map<String, dynamic>;
    return FbxProbeResult(json['kind'] == 'animation' ? 'animation' : 'mesh');
  } catch (error) {
    return FbxProbeResult('unreadable', detail: '$error');
  }
}

String _firstLine(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 'no stderr';
  final break_ = trimmed.indexOf('\n');
  return break_ < 0 ? trimmed : trimmed.substring(0, break_);
}

/// Shares one in-flight mesh import between everything that needs it.
///
/// Both the 3D preview and the texture diagnostics panel want the same parsed
/// mesh, and every widget rebuild used to launch its own importer subprocess.
/// Caching the [Future] (not the value) means widgets asking during the same
/// frame join one import instead of racing several.
class MeshLoadCache {
  MeshLoadCache._();

  static const maxEntries = 8;
  static final _entries = <String, Future<MeshModel>>{};

  /// Number of imports actually started. Test visibility only.
  static int importCount = 0;

  static String _keyFor(AssetItem asset, int fallbackCheckerSquareSize) =>
      '${asset.id}|$fallbackCheckerSquareSize';

  static Future<MeshModel> load(
    AssetItem asset, {
    List<AssetItem> allAssets = const [],
    int fallbackCheckerSquareSize = 16,
  }) {
    final key = _keyFor(asset, fallbackCheckerSquareSize);
    final cached = _entries.remove(key);
    if (cached != null) {
      // Reinsert to promote for LRU eviction.
      _entries[key] = cached;
      return cached;
    }

    importCount += 1;
    final future = loadMesh(
      asset,
      allAssets: allAssets,
      fallbackCheckerSquareSize: fallbackCheckerSquareSize,
    );
    _entries[key] = future;
    // Do not keep a failure cached forever; the next selection should retry.
    // Consumers still receive the error - this listener only stops it being
    // reported as unhandled.
    future.then<void>(
      (_) {},
      onError: (Object _) {
        _entries.remove(key);
      },
    );

    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    return future;
  }

  /// Call when the catalog changes: relink results depend on its contents.
  static void clear() {
    _entries.clear();
  }
}

/// Puts one chosen image on every material of a mesh.
///
/// The last resort when automatic resolution has nothing to work with: an OBJ
/// that names no material at all, or a model whose pack is not in the library.
/// The UVs are the model's own, so a correct atlas lands correctly; a wrong
/// one is obvious at a glance, which is the point of choosing by hand.
Future<MeshModel> applyChosenTexture(MeshModel mesh, String texturePath) async {
  // Through the cache, not past it. Every model in a pack is assigned the
  // same atlas, and reading and decoding a 2048x2048 PNG per model is what
  // a tagging pass does hundreds of times in a row; textureBitmap already
  // holds the decoded pixels with an LRU budget.
  final bitmap = await textureBitmap(texturePath);
  if (bitmap == null) return mesh;
  final pixels = bitmap.rgba;
  final image = await imageFromRgba(pixels, bitmap.width, bitmap.height);

  final materials = mesh.materials.isEmpty
      ? [const MeshMaterial(name: '', color: Color(0xffb9c2cc), textures: [])]
      : mesh.materials;
  return mesh.withMaterials([
    for (final material in materials)
      material.withBaseTexture(path: texturePath, image: image, pixels: pixels),
  ]);
}

/// The `.mtl` sidecar an OBJ names, read from wherever that OBJ lives.
///
/// The catalog is no help here: it holds 0 rows for `mtl`, because a sidecar
/// is not an asset anyone browses for. So the file is read beside the OBJ --
/// from the folder, or from the same archive entry's folder -- which is also
/// the only place the format says to look.
///
/// A sidecar that is missing or unreadable is not an error. It leaves every
/// material the flat grey it had before any of this existed, which is the
/// right answer for the 559 OBJ files on disk and the 94% of archive entries
/// that name no library at all.
Future<Map<String, ObjMaterialDefinition>> loadObjMaterialLibrary(
  AssetItem asset,
  String objText,
) async {
  final names = objMaterialLibraryNames(objText);
  if (names.isEmpty) return const {};

  final definitions = <String, ObjMaterialDefinition>{};
  for (final name in names) {
    String? text;
    try {
      if (isZipVirtualPath(asset.path)) {
        final zip = parseZipVirtualPath(asset.path);
        if (zip == null) continue;
        final bytes = await readZipVirtualAssetBytesByPath(
          buildZipVirtualPath(
            zip.zipPath,
            resolveZipRelativeEntryPath(zip.entryPath, name),
          ),
        );
        if (bytes != null && bytes.isNotEmpty) {
          text = utf8.decode(bytes, allowMalformed: true);
        }
      } else {
        final relative = name.replaceAll(
          RegExp(r'[\\/]'),
          Platform.pathSeparator,
        );
        final file = File(
          '${parentPath(asset.path)}${Platform.pathSeparator}$relative',
        );
        if (file.existsSync()) {
          // Bytes rather than readAsString: an exporter that wrote a material
          // name in the Windows codepage would otherwise throw here, and lose
          // the colours of every other material in the file with it.
          text = utf8.decode(await file.readAsBytes(), allowMalformed: true);
        }
      }
    } on Exception catch (_) {
      // Unreadable sidecar: the materials stay grey. Deliberately not fatal,
      // because the geometry is fine and a grey model beats no model.
    }
    if (text == null) continue;
    // Later libraries win on a name collision, which is the order an OBJ
    // declaring two of them implies.
    definitions.addAll(parseObjMaterialLibrary(text));
  }
  return definitions;
}

/// Resolves and decodes the base textures an OBJ's sidecar asked for.
///
/// Separate from [parseObjMesh] because decoding is asynchronous and the
/// parser is not, and separate from [loadObjMaterialLibrary] because
/// resolving a reference to a real file is a question about the catalog
/// rather than about the sidecar.
///
/// `allowFallbackLookup` is off: the sidecar named the file, so a near-miss
/// guess would be substituting a texture the artist did not ask for. A
/// reference that does not resolve leaves that material on its `Kd` colour,
/// and the discovery panel reports the reference as missing.
Future<MeshModel> withResolvedObjTextures(
  MeshModel mesh,
  String modelPath,
  List<AssetItem> allAssets,
) async {
  if (mesh.materials.every((material) => material.textures.isEmpty)) {
    return mesh;
  }

  final replacements = <MeshMaterial>[];
  for (final material in mesh.materials) {
    final reference = material.textures.isEmpty
        ? null
        : material.textures.first;
    final resolved = reference == null
        ? null
        : resolveTextureReference(
            modelPath,
            reference,
            allAssets: allAssets,
            allowFallbackLookup: false,
          );
    if (resolved == null) {
      replacements.add(material);
      continue;
    }
    // Reads through the texture cache, so an atlas named by several materials
    // -- which is the normal case in these kits -- is decoded once.
    final bitmap = await firstTextureBitmap([resolved]);
    if (bitmap == null) {
      replacements.add(material);
      continue;
    }
    replacements.add(
      material.withBaseTexture(
        path: resolved,
        image: await imageFromRgba(bitmap.rgba, bitmap.width, bitmap.height),
        pixels: bitmap.rgba,
      ),
    );
  }
  return mesh.withMaterials(replacements);
}

Future<MeshModel> loadMesh(
  AssetItem asset, {
  List<AssetItem> allAssets = const [],
  int fallbackCheckerSquareSize = 16,
}) async {
  if (asset.ext == 'obj') {
    String objText;
    if (isZipVirtualPath(asset.path)) {
      final bytes = await readZipVirtualAssetBytesByPath(asset.path);
      if (bytes == null || bytes.isEmpty) {
        throw const FormatException('Could not read OBJ bytes from ZIP entry.');
      }
      objText = utf8.decode(bytes, allowMalformed: true);
    } else {
      objText = await File(asset.path).readAsString();
    }
    final mesh = parseObjMesh(
      objText,
      asset.name,
      materialLibrary: await loadObjMaterialLibrary(asset, objText),
    );
    return _withInferredTexture(
      await withResolvedObjTextures(mesh, asset.path, allAssets),
      asset,
      allAssets,
    );
  }
  if (asset.ext == 'stl') {
    // Bytes, not text: a binary STL is the common case and decoding it as
    // text would corrupt the floats before the parser saw them.
    final bytes = isZipVirtualPath(asset.path)
        ? await readZipVirtualAssetBytesByPath(asset.path)
        : await File(asset.path).readAsBytes();
    if (bytes == null || bytes.isEmpty) {
      throw const FormatException('Could not read STL bytes.');
    }
    return parseStlMesh(bytes, asset.name);
  }
  if (asset.ext == 'glb' || asset.ext == 'gltf') {
    if (asset.ext == 'gltf' && isZipVirtualPath(asset.path)) {
      // Its geometry is in a .bin beside it in the archive, and the reader
      // is handed bytes rather than a folder. Say so rather than drawing an
      // empty mesh; every glTF here has an FBX or OBJ twin.
      throw const FormatException(
        'A .gltf inside an archive keeps its geometry in a separate file. '
        'Open the FBX or OBJ twin instead.',
      );
    }
    final bytes = isZipVirtualPath(asset.path)
        ? await readZipVirtualAssetBytesByPath(asset.path)
        : null;
    if (isZipVirtualPath(asset.path) && (bytes == null || bytes.isEmpty)) {
      throw const FormatException('Could not read GLB bytes from ZIP entry.');
    }
    // The same helper: it reads the extension off the label and hands the
    // file to cgltf, printing the JSON this decoder already reads.
    return _withInferredTexture(
      await importFbxWithUfbx(
        asset.path,
        asset.name,
        inputBytes: bytes,
        allAssets: allAssets,
        fallbackCheckerSquareSize: fallbackCheckerSquareSize,
      ),
      asset,
      allAssets,
    );
  }
  if (asset.ext == 'fbx') {
    fbxLog('Loading FBX mesh: ${asset.path}');
    final zipBytes = isZipVirtualPath(asset.path)
        ? await readZipVirtualAssetBytesByPath(asset.path)
        : null;
    if (isZipVirtualPath(asset.path) &&
        (zipBytes == null || zipBytes.isEmpty)) {
      throw const FormatException('Could not read FBX bytes from ZIP entry.');
    }
    return _withInferredTexture(
      await importFbxWithUfbx(
        asset.path,
        asset.name,
        inputBytes: zipBytes,
        allAssets: allAssets,
        fallbackCheckerSquareSize: fallbackCheckerSquareSize,
      ),
      asset,
      allAssets,
    );
  }
  throw FormatException(
    '${asset.ext.toUpperCase()} rendering is not implemented yet.',
  );
}

/// Puts the pack's own texture on a model that names none.
///
/// Here rather than inside the FBX and OBJ importers: both arrive at the
/// same question, the conditions are about the finished mesh, and
/// [renderAsset] and the tagging queue come through here too, so the
/// picture they embed is the picture the viewer draws.
Future<MeshModel> _withInferredTexture(
  MeshModel mesh,
  AssetItem asset,
  List<AssetItem> allAssets,
) async {
  if (allAssets.isEmpty) return mesh;
  if (!meshWantsInferredTexture(mesh)) return mesh;
  final inferred = findInferredTexture(asset, allAssets);
  if (inferred == null) return mesh;
  final applied = await applyChosenTexture(mesh, inferred.path);
  // applyChosenTexture hands back the same mesh when the image could not be
  // read; claiming a texture that did not load would be worse than grey.
  if (identical(applied, mesh)) return mesh;
  setInferredTextureSource(applied, inferred.source);
  fbxLog(
    'Inferred texture for ${asset.name}: ${inferred.path} '
    '(${inferred.source.name})',
  );
  return applied;
}

Future<MeshModel> importFbxWithUfbx(
  String path,
  String name, {
  Uint8List? inputBytes,
  List<AssetItem> allAssets = const [],
  int fallbackCheckerSquareSize = 16,
}) async {
  final helper = meshImporterPath();
  fbxLog('Using importer helper: $helper');
  if (!File(helper).existsSync()) {
    fbxLog('Importer helper missing: $helper');
    throw FormatException('FBX importer helper was not found at $helper.');
  }
  fbxLog('Launching importer for: $path');
  final result = await runMeshImporterOffThread(
    helper,
    path,
    inputBytes: inputBytes,
  );
  if (result.exitCode != 0) {
    final error = result.stderr.trim();
    fbxLog('Importer failed (${result.exitCode}): $error');
    throw FormatException(error.isEmpty ? 'ufbx importer failed.' : error);
  }
  fbxLog('Importer completed for: $path');

  countUiStage('importer json');
  final json = jsonDecode(result.stdout) as Map<String, dynamic>;
  fbxLog(
    'Importer JSON counts: vertices=${(json['vertices'] as List<dynamic>?)?.length ?? 0}, vertexColors=${(json['vertexColors'] as List<dynamic>?)?.length ?? 0}, faces=${(json['faces'] as List<dynamic>?)?.length ?? 0}, materials=${(json['materials'] as List<dynamic>?)?.length ?? 0}, textureFiles=${(json['textureFiles'] as List<dynamic>?)?.length ?? 0}, sceneTextures=${(json['sceneTextures'] as List<dynamic>?)?.length ?? 0}',
  );
  return meshModelFromImporterJson(
    json,
    modelPath: path,
    name: name,
    allAssets: allAssets,
    fallbackCheckerSquareSize: fallbackCheckerSquareSize,
  );
}

/// [runMeshImporter] on a worker isolate, for the full import.
///
/// The drain above is asynchronous, so the UI isolate's event loop has to turn
/// once for every pipe buffer the child fills -- and a Windows pipe holds
/// about 64 KB of the megabytes a model prints. A window that is busy for
/// seconds at a time therefore turns a 0.3 s import into minutes: measured at
/// 12 minutes and still unfinished for one 705 KB model, with the child
/// blocked after 0.25 s of CPU and the window's own thread pegged. On a
/// worker, nothing the window is doing can stall the pipe.
///
/// Probes stay on the caller's isolate: they print tens of bytes, which one
/// pipe buffer holds, and they already run inside a classify isolate.
Future<MeshImporterResult> runMeshImporterOffThread(
  String helper,
  String sourcePath, {
  Uint8List? inputBytes,
}) => Isolate.run(
  () => runMeshImporter(helper, sourcePath, inputBytes: inputBytes),
);

class MeshImporterResult {
  const MeshImporterResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

/// The helper always emits UTF-8. Both branches below must decode it as such:
/// `Process.run` would otherwise fall back to `systemEncoding` (the Windows
/// ANSI codepage), which mangles non-ASCII material names and texture paths.
Future<MeshImporterResult> runMeshImporter(
  String helper,
  String sourcePath, {
  Uint8List? inputBytes,
  bool probeOnly = false,
}) async {
  final arguments = <String>[
    if (inputBytes != null) '--stdin',
    if (probeOnly) '--probe',
    sourcePath,
  ];
  final process = await Process.start(helper, arguments);

  // Both pipes are drained at once, and the drains are started before
  // anything is written. Reading stdout to completion and only then reading
  // stderr deadlocks whenever the child writes more to stderr than the OS
  // pipe buffer holds: it blocks on that write, stops writing stdout, and
  // this side waits forever for a stdout that will never arrive. The debug
  // path (ASSET_ATLAS_DEBUG_SPACES) writes a line per mesh, which on a
  // 215-node kit is enough to reach it.
  // Kept as whole reads rather than as individual bytes: `expand` turned one
  // 64 KB read into 64 thousand stream events, and a 705 KB model prints
  // 5.3 MB of JSON. The builder keeps each read intact and hands the decoder
  // one typed list, which it has a fast path for.
  final stdoutChunks = BytesBuilder(copy: false);
  final stderrChunks = BytesBuilder(copy: false);
  final stdoutDone = process.stdout.forEach(stdoutChunks.add);
  final stderrDone = process.stderr.forEach(stderrChunks.add);

  // A path-based call writes nothing to stdin, so a child that has already
  // exited leaves a closed pipe here. That is not a failure of the import and
  // must not be reported as one -- and when bytes *were* owed, the exit code
  // and stderr say so, which is the verdict that counts.
  try {
    if (inputBytes != null) {
      process.stdin.add(inputBytes);
    }
    await process.stdin.close();
  } on IOException catch (_) {
    // The child is gone or no longer listening; the exit code decides.
  }

  await stdoutDone;
  await stderrDone;
  final exitCode = await process.exitCode;
  return MeshImporterResult(
    exitCode: exitCode,
    stdout: utf8.decode(stdoutChunks.takeBytes(), allowMalformed: true),
    stderr: utf8.decode(stderrChunks.takeBytes(), allowMalformed: true),
  );
}

Future<MeshModel> meshModelFromImporterJson(
  Map<String, dynamic> json, {
  required String modelPath,
  required String name,
  List<AssetItem> allAssets = const [],
  int fallbackCheckerSquareSize = 16,
}) async {
  if (json['kind'] == 'animation') {
    final names = ((json['animationNames'] as List<dynamic>?) ?? const [])
        .map((value) => value.toString())
        .where((value) => value.trim().isNotEmpty)
        .toList();
    return MeshModel(
      name: name,
      vertices: const [],
      faces: const [],
      kind: FbxContentKind.animation,
      animationStacks: (json['animationStacks'] as num?)?.toInt() ?? 0,
      skeleton: SkeletonAnimation.fromJson(
        json['skeleton'] as Map<String, dynamic>?,
      ),
      boneCount: (json['bones'] as num?)?.toInt() ?? 0,
      durationSeconds: (json['durationSeconds'] as num?)?.toDouble() ?? 0,
      animationNames: names,
    );
  }

  final vertices = (json['vertices'] as List<dynamic>).map((item) {
    final values = item as List<dynamic>;
    return Vec3(
      (values[0] as num).toDouble(),
      (values[1] as num).toDouble(),
      (values[2] as num).toDouble(),
    );
  }).toList();
  final importedFaces = json['faces'] as List<dynamic>;
  final namedUvsByFace = List.generate(
    importedFaces.length,
    (_) => <String, List<Vec2>>{},
  );
  for (final item in ((json['uvSets'] as List<dynamic>?) ?? const [])) {
    final uvSet = item as Map<String, dynamic>;
    final name = (uvSet['name'] as String?)?.trim() ?? '';
    if (name.isEmpty) continue;
    final uvFaces = (uvSet['faces'] as List<dynamic>?) ?? const [];
    for (
      var faceIndex = 0;
      faceIndex < uvFaces.length && faceIndex < namedUvsByFace.length;
      faceIndex += 1
    ) {
      final values = uvFaces[faceIndex] as List<dynamic>;
      if (values.length < 6) continue;
      namedUvsByFace[faceIndex][name] = [
        Vec2((values[0] as num).toDouble(), (values[1] as num).toDouble()),
        Vec2((values[2] as num).toDouble(), (values[3] as num).toDouble()),
        Vec2((values[4] as num).toDouble(), (values[5] as num).toDouble()),
      ];
    }
  }
  final objectNames = ((json['objects'] as List<dynamic>?) ?? const [])
      .map((value) => value.toString())
      .toList();
  final faceObjects = (json['faceObjects'] as List<dynamic>?) ?? const [];
  final faces = importedFaces.indexed.map((entry) {
    final faceIndex = entry.$1;
    final item = entry.$2;
    final values = item as List<dynamic>;
    return MeshFace(
      [
        (values[0] as num).toInt(),
        (values[1] as num).toInt(),
        (values[2] as num).toInt(),
      ],
      values.length > 3 ? (values[3] as num).toInt() : 0,
      values.length >= 10
          ? [
              Vec2(
                (values[4] as num).toDouble(),
                (values[5] as num).toDouble(),
              ),
              Vec2(
                (values[6] as num).toDouble(),
                (values[7] as num).toDouble(),
              ),
              Vec2(
                (values[8] as num).toDouble(),
                (values[9] as num).toDouble(),
              ),
            ]
          : const [],
      namedUvsByFace[faceIndex],
      faceIndex < faceObjects.length
          ? (faceObjects[faceIndex] as num).toInt()
          : 0,
    );
  }).toList();
  final skin = SkinBinding.fromJson(json['skin'] as Map<String, dynamic>?);
  final restSkeleton = SkeletonAnimation.fromJson(
    json['skeleton'] as Map<String, dynamic>?,
  );
  final vertexColors = ((json['vertexColors'] as List<dynamic>?) ?? const [])
      .map((item) {
        final values = item as List<dynamic>;
        final r = (((values[0] as num).toDouble()).clamp(0, 1) * 255).round();
        final g = (((values[1] as num).toDouble()).clamp(0, 1) * 255).round();
        final b = (((values[2] as num).toDouble()).clamp(0, 1) * 255).round();
        final a = values.length > 3
            ? (((values[3] as num).toDouble()).clamp(0, 1) * 255).round()
            : 255;
        return Color.fromARGB(a, r, g, b);
      })
      .toList();
  if (vertexColorSetIsUnusable(vertexColors)) {
    fbxLog(
      'Discarding ${vertexColors.length} vertex colors for $name: the whole '
      'set is black or fully transparent, which would render the mesh black.',
    );
    vertexColors.clear();
  }
  final nonWhiteVertexColors = vertexColors.where((color) {
    final r = (color.r * 255).round().clamp(0, 255);
    final g = (color.g * 255).round().clamp(0, 255);
    final b = (color.b * 255).round().clamp(0, 255);
    return r < 250 || g < 250 || b < 250;
  }).length;
  if (vertexColors.isNotEmpty) {
    fbxLog(
      'Vertex color stats for $name: total=${vertexColors.length}, nonWhite=$nonWhiteVertexColors',
    );
  }
  final materials = <MeshMaterial>[];
  for (final item in ((json['materials'] as List<dynamic>?) ?? const [])) {
    final material = item as Map<String, dynamic>;
    final color =
        (material['color'] as List<dynamic>?) ?? const [0.56, 0.72, 0.85];
    final opacity = ((material['opacity'] as num?)?.toDouble() ?? 1.0).clamp(
      0.0,
      1.0,
    );
    final roughness = ((material['roughness'] as num?)?.toDouble() ?? 0.7)
        .clamp(0.0, 1.0);
    final metalness = ((material['metalness'] as num?)?.toDouble() ?? 0.0)
        .clamp(0.0, 1.0);
    final specularFactor =
        ((material['specularFactor'] as num?)?.toDouble() ?? 0.2).clamp(
          0.0,
          2.0,
        );
    final emissiveFactor =
        ((material['emissiveFactor'] as num?)?.toDouble() ?? 0.0).clamp(
          0.0,
          8.0,
        );
    final emissiveValues =
        (material['emissiveColor'] as List<dynamic>?) ?? const [0.0, 0.0, 0.0];
    final emissiveColor = Color.fromARGB(
      255,
      (((emissiveValues[0] as num).toDouble()).clamp(0, 1) * 255).round(),
      (((emissiveValues[1] as num).toDouble()).clamp(0, 1) * 255).round(),
      (((emissiveValues[2] as num).toDouble()).clamp(0, 1) * 255).round(),
    );
    final textureRefs = ((material['textures'] as List<dynamic>?) ?? const [])
        .cast<String>();
    final uvSet = (material['uvSet'] as String?)?.trim() ?? '';
    final embeddedTextureBase64 =
        (material['embeddedTextureBase64'] as String?) ?? '';
    // The base colour may only come from a reference that is a base colour.
    //
    // `textures` holds every reference the material names, the normal and
    // emissive maps included, and the base slot used to take the first of
    // them that resolved. That is right only while the colour map resolves
    // first: SM_Wep_Mining_Laser_01 names a colour map and an emissive map,
    // the colour map resolved to nothing, and the emissive became the base
    // colour -- so the model drew as a black silhouette with a few bright
    // spots, while the material still reported a texture as found.
    //
    // Two filters, because either can be the one that knows. The importer
    // declares `normalTexture` and `emissiveTexture` outright, and a name
    // that says what channel it is says so whether or not it was declared.
    final declaredChannelRefs = {
      ((material['normalTexture'] as String?) ?? '').trim(),
      ((material['emissiveTexture'] as String?) ?? '').trim(),
    }..removeWhere((reference) => reference.isEmpty);
    bool isBaseColourRef(String reference) {
      if (declaredChannelRefs.contains(reference.trim())) return false;
      final base = reference
          .split(_pathSeparatorPattern)
          .last
          .toLowerCase()
          .replaceAll(_extensionPattern, '');
      return textureChannelWord(base).isEmpty;
    }

    String? resolve(String reference) => resolveTextureReference(
      modelPath,
      reference,
      allAssets: allAssets,
      allowFallbackLookup: false,
    );

    // Resolved once each, then split. Resolving twice would pay the relink
    // twice, and the relink is the expensive half of building a material.
    final resolutions = [
      for (final reference in textureRefs)
        (reference: reference, resolved: resolve(reference)),
    ];
    // Every channel, which is what the material genuinely resolved and what
    // the diagnostics, the palette matching and inspect_model all report. An
    // emissive map that resolved did resolve; it is simply not a base colour.
    final resolvedTextures = [
      for (final each in resolutions)
        if (each.resolved != null) each.resolved!,
    ];
    // Only what may colour a face.
    final resolvedBaseColours = [
      for (final each in resolutions)
        if (each.resolved != null && isBaseColourRef(each.reference))
          each.resolved!,
    ];
    fbxLog(
      'Material ${(material['name'] as String?) ?? 'Material'} refs=${textureRefs.length} resolved=${resolvedTextures.length}',
    );
    // Both of these read through the texture cache, so the atlas this
    // material names is read off disk and decoded once however many
    // materials and however many assets in the pack point at it.
    final textureColor = await firstTextureAverageColor(resolvedBaseColours);
    ui.Image? textureImage;
    Uint8List? texturePixels;
    if (embeddedTextureBase64.isNotEmpty) {
      try {
        textureImage = await decodeImage(base64Decode(embeddedTextureBase64));
        fbxLog(
          'Decoded embedded texture for ${(material['name'] as String?) ?? 'Material'} '
          '(${textureImage.width}x${textureImage.height})',
        );
        // Not cached: this one arrives inside the model rather than from a
        // path, so there is nothing to key it on.
        final data = await textureImage.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        texturePixels = data?.buffer.asUint8List();
      } catch (error) {
        fbxLog('Embedded texture decode failed: $error');
      }
    }
    if (textureImage == null) {
      // The pixels come from the cache, so single-texel faces can be filled
      // directly without reading the image back per asset.
      final bitmap = await firstTextureBitmap(resolvedBaseColours);
      if (bitmap != null) {
        textureImage = await imageFromRgba(
          bitmap.rgba,
          bitmap.width,
          bitmap.height,
        );
        texturePixels = bitmap.rgba;
      }
    }

    // Normal map: resolved through the same pipeline as the base texture, and
    // read back to CPU because shading here is computed per face, not on the
    // GPU.
    final normalRef = (material['normalTexture'] as String?)?.trim() ?? '';
    Uint8List? normalPixels;
    var normalWidth = 0;
    var normalHeight = 0;
    if (normalRef.isNotEmpty) {
      final resolvedNormal = resolveTextureReference(
        modelPath,
        normalRef,
        allAssets: allAssets,
        allowFallbackLookup: false,
      );
      if (resolvedNormal != null) {
        try {
          // Pixels only: shading reads these on the CPU and nothing displays
          // a normal map, so no ui.Image is built for it. The one that used
          // to be built here was never disposed.
          final normal = await firstTextureBitmap([resolvedNormal]);
          if (normal != null) {
            normalPixels = normal.rgba;
            normalWidth = normal.width;
            normalHeight = normal.height;
            fbxLog(
              'Normal map for ${(material['name'] as String?) ?? 'Material'}: '
              '$resolvedNormal (${normalWidth}x$normalHeight)',
            );
          }
        } catch (error) {
          fbxLog('Normal map decode failed: $error');
        }
      } else {
        fbxLog('Normal map referenced but not resolved: $normalRef');
      }
    }

    // Emissive: same resolution path, sampled additively so lit signage and
    // screens are not flattened to their base colour.
    final emissiveRef = (material['emissiveTexture'] as String?)?.trim() ?? '';
    Uint8List? emissivePixels;
    var emissiveWidth = 0;
    var emissiveHeight = 0;
    if (emissiveRef.isNotEmpty) {
      final resolvedEmissive = resolveTextureReference(
        modelPath,
        emissiveRef,
        allAssets: allAssets,
        allowFallbackLookup: false,
      );
      if (resolvedEmissive != null) {
        try {
          // Pixels only, for the same reason as the normal map.
          final emissive = await firstTextureBitmap([resolvedEmissive]);
          if (emissive != null) {
            emissivePixels = emissive.rgba;
            emissiveWidth = emissive.width;
            emissiveHeight = emissive.height;
          }
        } catch (error) {
          fbxLog('Emissive decode failed: $error');
        }
      }
    }

    materials.add(
      MeshMaterial(
        name: (material['name'] as String?) ?? 'Material',
        color: Color.fromARGB(
          255,
          (((color[0] as num).toDouble()).clamp(0, 1) * 255).round(),
          (((color[1] as num).toDouble()).clamp(0, 1) * 255).round(),
          (((color[2] as num).toDouble()).clamp(0, 1) * 255).round(),
        ),
        textures: textureRefs,
        resolvedTextures: resolvedTextures,
        textureColor: textureColor,
        textureImage: textureImage,
        texturePixels: texturePixels,
        normalTexture: normalRef,
        emissiveTexture: emissiveRef,
        emissivePixels: emissivePixels,
        emissiveWidth: emissiveWidth,
        emissiveHeight: emissiveHeight,
        normalPixels: normalPixels,
        normalWidth: normalWidth,
        normalHeight: normalHeight,
        textureWidth: textureImage?.width ?? 0,
        textureHeight: textureImage?.height ?? 0,
        opacity: opacity,
        roughness: roughness,
        metalness: metalness,
        specularFactor: specularFactor,
        emissiveFactor: emissiveFactor,
        emissiveColor: emissiveColor,
        shaderType: (material['shaderType'] as num?)?.toInt() ?? -1,
        shadingModel: (material['shadingModel'] as String?) ?? '',
        uvSet: uvSet,
        hasEmbeddedTexture: embeddedTextureBase64.isNotEmpty,
      ),
    );
  }
  final textureFiles = ((json['textureFiles'] as List<dynamic>?) ?? const [])
      .cast<String>()
      .where((path) => path.isNotEmpty)
      .toList();
  final sceneTextureRefs =
      ((json['sceneTextures'] as List<dynamic>?) ?? const [])
          .map((item) {
            if (item is String) {
              return item;
            }
            if (item is! Map<String, dynamic>) {
              return null;
            }
            final filename = (item['filename'] as String?)?.trim() ?? '';
            final relative =
                (item['relativeFilename'] as String?)?.trim() ?? '';
            final absolute =
                (item['absoluteFilename'] as String?)?.trim() ?? '';
            return [
              filename,
              relative,
              absolute,
            ].firstWhere((value) => value.isNotEmpty, orElse: () => '');
          })
          .whereType<String>()
          .where((path) => path.isNotEmpty)
          .toList();
  if (sceneTextureRefs.isNotEmpty) {
    fbxLog(
      'Scene texture references: ${sceneTextureRefs.take(6).join(' | ')}${sceneTextureRefs.length > 6 ? ' ...' : ''}',
    );
  }

  if (materials.isEmpty && faces.any((face) => face.uvsFor(null).length == 3)) {
    final declaredResolved = <String>{};
    for (final texture in [...textureFiles, ...sceneTextureRefs]) {
      final resolved = resolveTextureReference(
        modelPath,
        texture,
        allAssets: allAssets,
        allowFallbackLookup: false,
      );
      if (resolved != null) {
        declaredResolved.add(resolved);
      }
    }

    if (declaredResolved.isNotEmpty) {
      final resolvedList = declaredResolved.toList();
      final declaredColor = await firstTextureAverageColor(resolvedList);
      final declaredImage = await firstTextureImage(resolvedList);
      materials.add(
        MeshMaterial(
          name: 'DeclaredTexture',
          color: const Color(0xff8fb8d8),
          textures: [...textureFiles, ...sceneTextureRefs],
          resolvedTextures: resolvedList,
          textureColor: declaredColor,
          textureImage: declaredImage,
          opacity: 1.0,
          roughness: 0.7,
          metalness: 0.0,
          specularFactor: 0.2,
          emissiveFactor: 0.0,
          emissiveColor: const Color(0xff000000),
          shaderType: -1,
          shadingModel: 'declared',
        ),
      );
      fbxLog('Applied declared FBX texture reference: ${resolvedList.first}');
    }
  }

  if (materials.isEmpty && faces.any((face) => face.uvsFor(null).length == 3)) {
    const checkerTextureSize = 256;
    final checkerCells = math.max(
      2,
      (checkerTextureSize / fallbackCheckerSquareSize).round(),
    );
    final checkerImage = await createCheckerboardTextureImage(
      size: checkerTextureSize,
      cells: checkerCells,
    );
    materials.add(
      MeshMaterial(
        name: 'CheckerFallback',
        color: const Color(0xff8fb8d8),
        textures: const [],
        resolvedTextures: const [],
        textureColor: const Color(0xffcbd5e1),
        textureImage: checkerImage,
        opacity: 1.0,
        roughness: 0.7,
        metalness: 0.0,
        specularFactor: 0.2,
        emissiveFactor: 0.0,
        emissiveColor: const Color(0xff000000),
        shaderType: -1,
        shadingModel: 'checker',
      ),
    );
    fbxLog(
      'Applied checkerboard fallback texture for materialless FBX: $modelPath',
    );
  }

  if (vertices.isEmpty || faces.isEmpty) {
    throw const FormatException('ufbx returned no renderable geometry.');
  }
  final uvFaces = faces.where((face) => face.uvsFor(null).length == 3).length;
  final texturedMaterials = materials
      .where((material) => material.textureImage != null)
      .length;
  fbxLog(
    'Mesh summary for $name: vertices=${vertices.length}, faces=${faces.length}, uvFaces=$uvFaces, materials=${materials.length}, texturedMaterials=$texturedMaterials, vertexColors=${vertexColors.length}, nonWhiteVertexColors=$nonWhiteVertexColors',
  );
  return MeshModel(
    name: name,
    vertices: vertices,
    faces: faces,
    materials: materials,
    textureFiles: textureFiles,
    vertexColors: vertexColors,
    skin: skin,
    skeleton: restSkeleton,
    framing: MeshFraming.fromJson(json),
    objectNames: objectNames,
  );
}

/// Where `atlas_embed.py` lives, relative to the app.
///
/// Packaged beside the executable in a release; two directories up in a
/// development checkout, where the app runs from build/windows/.../Release
/// and the MCP sits in work/atlas_mcp.
String? embedderScriptPath() {
  final separator = Platform.pathSeparator;
  // Walked up from the executable, not from the working directory: a GUI
  // process is started with whatever directory the launcher happened to be
  // in, so relative candidates resolve somewhere arbitrary. The first
  // version of this looked for 'work/atlas_mcp/...' and found nothing.
  var directory = File(Platform.resolvedExecutable).parent;
  // Five levels covers build/windows/x64/runner/Release; a few more cost
  // nothing and survive the layout changing.
  for (var depth = 0; depth < 8; depth += 1) {
    for (final relative in <String>[
      'atlas_mcp${separator}atlas_embed.py',
      'work${separator}atlas_mcp${separator}atlas_embed.py',
    ]) {
      final candidate = File('${directory.path}$separator$relative');
      if (candidate.existsSync()) return candidate.path;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) break;
    directory = parent;
  }
  return null;
}

/// The Python that can run the embedder, or null if none of them can.
///
/// Probed rather than assumed, and the probe is the embedder's own --
/// `--probe` loads both towers, so a Python that exists but is missing
/// onnxruntime is rejected here rather than twenty minutes into a run.
/// Cached: the probe costs a few seconds.
String? _cachedPython;
bool _pythonProbed = false;

Future<String?> findEmbedderPython({String? script}) async {
  if (_pythonProbed) return _cachedPython;
  _pythonProbed = true;
  final target = script ?? embedderScriptPath();
  if (target == null) return null;
  for (final candidate in const ['python', 'python3', 'py']) {
    try {
      final probe = await Process.run(candidate, [
        '-P',
        target,
        '--probe',
      ], workingDirectory: File(target).parent.path);
      if (probe.exitCode == 0) {
        _cachedPython = candidate;
        return candidate;
      }
    } on ProcessException catch (_) {
      // Not on PATH under that name; try the next.
    }
  }
  return null;
}

String meshImporterPath() {
  final executableDir = File(Platform.resolvedExecutable).parent.path;
  final packaged =
      '$executableDir${Platform.pathSeparator}asset_atlas_mesh_importer.exe';
  if (File(packaged).existsSync()) return packaged;

  // flutter_test runs from the project but uses flutter_tester.exe from the SDK,
  // so the packaged sibling lookup cannot find a locally-built native helper.
  final developmentBuild = File(
    'build${Platform.pathSeparator}windows${Platform.pathSeparator}x64'
    '${Platform.pathSeparator}runner${Platform.pathSeparator}Release'
    '${Platform.pathSeparator}asset_atlas_mesh_importer.exe',
  ).absolute.path;
  if (File(developmentBuild).existsSync()) return developmentBuild;
  return packaged;
}
/// One material as an `.mtl` sidecar describes it.
///
/// Only the two fields that change a picture. `Ks`, `Ns`, `Ni` and `illum`
/// describe a lighting model this renderer does not implement, so reading
/// them would mean storing numbers nothing looks at.
class ObjMaterialDefinition {
  const ObjMaterialDefinition({this.color, this.diffuseTexture});

  /// `Kd`, or null when the material did not state one.
  final Color? color;

  /// `map_Kd` verbatim, still relative to the sidecar's own folder.
  final String? diffuseTexture;
}

/// The `mtllib` files an OBJ asks for, in the order it names them.
///
/// Separate from [parseObjMesh] because the sidecar has to be read before the
/// mesh can be parsed with it, and the caller is the only one that knows
/// whether "beside the OBJ" means a folder or an open archive.
List<String> objMaterialLibraryNames(String objText) {
  final names = <String>[];
  for (final rawLine in objText.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (!line.toLowerCase().startsWith('mtllib ')) continue;
    final name = line.substring(7).trim();
    if (name.isNotEmpty && !names.contains(name)) names.add(name);
  }
  return names;
}

/// Reads an `.mtl` sidecar: the per-material colours and diffuse textures.
///
/// Nothing read a `.mtl` until now, so every OBJ in the library drew in one
/// flat grey however many materials it declared. `ship_dark.obj` names five
/// -- wood, woodDark, iron, window, textile -- and they were all the same
/// colour on screen.
///
/// Measured over the 4,189 OBJ files on disk: 3,429 have a sidecar carrying
/// `Kd` colours and no texture at all, 201 name a texture with `map_Kd`, and
/// 559 have no sidecar. So for most of this library the sidecar holds colour
/// rather than an image, and reading only `map_Kd` would have fixed the rarer
/// half of the problem.
///
/// `Kd` is scaled straight from 0..1 to 0..255 with no gamma step. That is
/// what the FBX path does with the same quantity, and matching it means an
/// OBJ and its FBX twin draw the same colour -- which matters more here than
/// colorimetric correctness, because the twins sit side by side in this
/// library and a visible difference between them reads as a bug.
Map<String, ObjMaterialDefinition> parseObjMaterialLibrary(String mtlText) {
  final definitions = <String, ObjMaterialDefinition>{};
  var currentName = '';
  Color? currentColor;
  String? currentTexture;

  void commit() {
    if (currentName.isEmpty) return;
    definitions[currentName] = ObjMaterialDefinition(
      color: currentColor,
      diffuseTexture: currentTexture,
    );
  }

  for (final rawLine in mtlText.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final space = line.indexOf(RegExp(r'\s'));
    if (space <= 0) continue;
    final keyword = line.substring(0, space).toLowerCase();
    final value = line.substring(space + 1).trim();

    if (keyword == 'newmtl') {
      commit();
      currentName = value;
      currentColor = null;
      currentTexture = null;
    } else if (keyword == 'kd') {
      final parts = value.split(RegExp(r'\s+'));
      if (parts.length < 3) continue;
      final channels = [
        for (final part in parts.take(3)) double.tryParse(part),
      ];
      if (channels.any((channel) => channel == null)) continue;
      currentColor = Color.fromARGB(
        255,
        (channels[0]!.clamp(0.0, 1.0) * 255).round(),
        (channels[1]!.clamp(0.0, 1.0) * 255).round(),
        (channels[2]!.clamp(0.0, 1.0) * 255).round(),
      );
    } else if (keyword == 'map_kd') {
      // The whole remainder, not the last token: a texture path may contain
      // spaces. The format also allows option flags before the filename
      // (`map_Kd -o 0 0 0 wood.png`); none of the 357 map_Kd lines in this
      // library uses one, so rather than guess at where the options end,
      // leave such a line unread and let the warning say the texture was not
      // found. A wrong texture is worse than a missing one.
      if (value.startsWith('-')) continue;
      if (value.isNotEmpty) currentTexture = value;
    }
  }
  commit();
  return definitions;
}

/// Parses an OBJ, including the parts the first version threw away.
///
/// `vt` lines and the `v/vt/vn` corner references were being dropped, so an
/// OBJ could never be textured no matter what else resolved -- a Synty barn
/// carries 12k texture coordinates and arrived with none. `usemtl` splits the
/// mesh into materials and the sidecar those names are looked up in gives
/// each one its colour and texture; an OBJ that names neither still parses,
/// it just gets one unnamed material.
///
/// [materialLibrary] is the sidecar already read, from
/// [parseObjMaterialLibrary]. It is a parameter rather than a file this
/// function opens so that the parser stays text-in, mesh-out: the sidecar may
/// be on disk beside the OBJ or an entry in an archive this function has no
/// handle on, and [loadMesh] is where that distinction already lives. Empty
/// is the old behaviour -- every material flat grey.
MeshModel parseObjMesh(
  String text,
  String name, {
  Map<String, ObjMaterialDefinition> materialLibrary = const {},
}) {
  final vertices = <Vec3>[];
  final texCoords = <Vec2>[];
  final faces = <MeshFace>[];
  final materialNames = <String>[];
  var currentMaterial = 0;

  int? resolveIndex(String token, int count) {
    final raw = int.tryParse(token);
    if (raw == null || raw == 0) return null;
    // OBJ indices are 1-based, and negative counts back from the current end.
    final index = raw < 0 ? count + raw : raw - 1;
    return index >= 0 && index < count ? index : null;
  }

  for (final rawLine in text.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.startsWith('v ')) {
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length >= 4) {
        vertices.add(
          Vec3(
            double.parse(parts[1]),
            double.parse(parts[2]),
            double.parse(parts[3]),
          ),
        );
      }
    } else if (line.startsWith('vt ')) {
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length >= 3) {
        // OBJ's V axis points up; the sampler's points down.
        texCoords.add(
          Vec2(
            double.tryParse(parts[1]) ?? 0,
            1 - (double.tryParse(parts[2]) ?? 0),
          ),
        );
      }
    } else if (line.startsWith('usemtl ')) {
      final material = line.substring(7).trim();
      final existing = materialNames.indexOf(material);
      if (existing >= 0) {
        currentMaterial = existing;
      } else {
        materialNames.add(material);
        currentMaterial = materialNames.length - 1;
      }
    } else if (line.startsWith('f ')) {
      final indices = <int>[];
      final uvs = <Vec2?>[];
      for (final token in line.substring(2).trim().split(RegExp(r'\s+'))) {
        final fields = token.split('/');
        final vertexIndex = resolveIndex(fields.first, vertices.length);
        if (vertexIndex == null) continue;
        indices.add(vertexIndex);
        // The middle field is the texture coordinate; "v//vn" leaves it empty.
        final uvIndex = fields.length > 1 && fields[1].isNotEmpty
            ? resolveIndex(fields[1], texCoords.length)
            : null;
        uvs.add(uvIndex == null ? null : texCoords[uvIndex]);
      }
      _addTriangulatedFace(indices, faces, uvs: uvs, material: currentMaterial);
    }
  }
  if (vertices.isEmpty || faces.isEmpty) {
    throw const FormatException('No OBJ geometry found.');
  }

  const flatGrey = Color(0xffb9c2cc);
  final materials = [
    for (final materialName in materialNames)
      () {
        final defined = materialLibrary[materialName];
        final reference = defined?.diffuseTexture;
        return MeshMaterial(
          name: materialName,
          // Grey only when the sidecar is absent or said nothing. A material
          // the sidecar does describe draws in its own colour, which is what
          // makes ship_dark's wood, iron and window three colours instead of
          // one.
          color: defined?.color ?? flatGrey,
          textures: reference == null ? const [] : [reference],
        );
      }(),
  ];
  // The texture references, not the sidecar names. `mtllib` used to go here,
  // so the only "texture" an OBJ could offer the resolver was `ship_dark.mtl`
  // -- which is not an image, so it resolved to nothing and was then reported
  // as a missing texture. The sidecar is read now, so what goes here is what
  // it asked for.
  final references = <String>[
    for (final material in materials)
      if (material.textures.isNotEmpty) material.textures.first,
  ];
  return MeshModel.normalized(
    name: name,
    vertices: vertices,
    faces: faces,
    materials: materials.isEmpty
        ? const [MeshMaterial(name: '', color: flatGrey, textures: [])]
        : materials,
    textureFiles: references.toSet().toList(),
  );
}

/// Whether these bytes are a binary STL rather than an ASCII one.
///
/// The triangle count in the header is the only reliable test. A binary STL
/// may *begin* with the word "solid" -- several exporters write their product
/// name into the 80-byte header and it often starts that way -- so sniffing
/// for that word reads them as ASCII, finds no `vertex` lines, and reports a
/// file with geometry as having none.
///
/// The arithmetic cannot mistake an ASCII file for a binary one. Bytes 80..84
/// of an ASCII file are text, and the smallest byte text uses is 0x09, so the
/// little-endian count read there is at least 0x09090909 -- 151 million
/// triangles, which would need a 7.5 GB file to satisfy.
bool looksLikeBinaryStl(Uint8List bytes) {
  if (bytes.length < 84) return false;
  final declared = ByteData.sublistView(
    bytes,
    80,
    84,
  ).getUint32(0, Endian.little);
  if (declared == 0) return false;
  // Not an exact length match: exporters pad the end, and a file with
  // trailing bytes is still a file whose triangles are all present.
  return bytes.length >= 84 + declared * 50;
}

/// A triangle soup from an STL file, binary or ASCII.
///
/// STL is the simplest format in the library and the poorest: triangles, and
/// nothing else. No UVs, no materials, no units, no object names. So these
/// draw in the same flat colour an OBJ with no `mtllib` does, which is all
/// the format can carry -- a grey render of an STL is correct, not a failure
/// to find its texture.
///
/// The per-facet normals are read past. They are routinely zero or wrong in
/// files exported by CAD tools, and the renderer derives its own from the
/// winding regardless (see renderer_geometry_test.dart), so storing them
/// would be storing something nothing reads.
///
/// Vertices are not welded. A triangle soup repeats every shared corner, so
/// this is three vertices per face where a welded mesh would be about one --
/// but shading here is per face, so welding would change no pixel, and the
/// largest STL in this library is 0.26 MB, about 5,500 triangles.
MeshModel parseStlMesh(Uint8List bytes, String name) {
  final vertices = <Vec3>[];
  final faces = <MeshFace>[];

  void addTriangle(Vec3 a, Vec3 b, Vec3 c) {
    final first = vertices.length;
    vertices
      ..add(a)
      ..add(b)
      ..add(c);
    faces.add(MeshFace([first, first + 1, first + 2]));
  }

  if (looksLikeBinaryStl(bytes)) {
    final declared = ByteData.sublistView(
      bytes,
      80,
      84,
    ).getUint32(0, Endian.little);
    final data = ByteData.sublistView(bytes);
    for (var triangle = 0; triangle < declared; triangle += 1) {
      // 84 past the header and the count, 50 per triangle, 12 past the
      // facet normal to reach the first corner.
      final corner = 84 + triangle * 50 + 12;
      if (corner + 36 > bytes.length) break;
      Vec3 at(int offset) => Vec3(
        data.getFloat32(offset, Endian.little),
        data.getFloat32(offset + 4, Endian.little),
        data.getFloat32(offset + 8, Endian.little),
      );
      addTriangle(at(corner), at(corner + 12), at(corner + 24));
    }
  } else {
    final text = utf8.decode(bytes, allowMalformed: true);
    final pending = <Vec3>[];
    for (final rawLine in text.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      // Lowercased for the keyword only: the convention is lower case and
      // most writers follow it, but not all of them do.
      if (!line.toLowerCase().startsWith('vertex')) continue;
      final parts = line.split(RegExp(r'\s+'));
      if (parts.length < 4) continue;
      final x = double.tryParse(parts[1]);
      final y = double.tryParse(parts[2]);
      final z = double.tryParse(parts[3]);
      if (x == null || y == null || z == null) continue;
      pending.add(Vec3(x, y, z));
      if (pending.length == 3) {
        addTriangle(pending[0], pending[1], pending[2]);
        pending.clear();
      }
    }
    // A facet cut short by a truncated file contributes nothing rather than a
    // triangle with an invented corner.
  }

  if (faces.isEmpty) {
    throw const FormatException('No STL geometry found.');
  }
  return MeshModel.normalized(
    name: name,
    vertices: vertices,
    faces: faces,
    materials: const [
      MeshMaterial(name: '', color: Color(0xffb9c2cc), textures: []),
    ],
  );
}

void _addTriangulatedFace(
  List<int> indices,
  List<MeshFace> faces, {
  List<Vec2?> uvs = const [],
  int material = 0,
}) {
  if (indices.length < 3) return;
  // A fan from the first corner. The UVs have to be fanned the same way, and
  // a partly-textured polygon contributes none rather than a mix.
  for (var i = 1; i < indices.length - 1; i += 1) {
    final corners = [0, i, i + 1];
    final faceUvs = <Vec2>[];
    if (uvs.length == indices.length) {
      for (final corner in corners) {
        final uv = uvs[corner];
        if (uv == null) {
          faceUvs.clear();
          break;
        }
        faceUvs.add(uv);
      }
    }
    faces.add(
      MeshFace(
        [indices[0], indices[i], indices[i + 1]],
        material,
        faceUvs.length == 3 ? faceUvs : const [],
      ),
    );
  }
}

/// How much of a vertex-colour set must be black before it is discarded.
const unusableVertexColorFraction = 0.9;

/// Whether a vertex-colour set should be thrown away rather than applied.
///
/// Vertex colours multiply the shaded surface, so a set that is essentially
/// all black renders the mesh black however well its textures resolved. No
/// asset means that: it is what an exporter writes for a colour layer nothing
/// ever filled in.
///
/// A threshold rather than an exact test, because `PolygonSyntyCharacter.fbx`
/// ships 14,688 vertex colours of which 14,628 are black and exactly 60 are
/// white -- and those 60 strays were enough to defeat an all-or-nothing rule
/// while leaving 99.6% of the model rendering black.
///
/// Black *parts* of a model are real art. A model that is almost entirely
/// black is not, and drawing it black helps nobody.
bool vertexColorSetIsUnusable(List<Color> colors) {
  if (colors.isEmpty) return false;
  var black = 0;
  for (final color in colors) {
    final isBlack =
        (color.r * 255).round() <= 2 &&
        (color.g * 255).round() <= 2 &&
        (color.b * 255).round() <= 2;
    // Fully transparent is the same kind of artifact.
    if (isBlack || (color.a * 255).round() <= 2) black += 1;
  }
  return black >= colors.length * unusableVertexColorFraction;
}

/// Bumped whenever the scanner's rules change what gets indexed, so a catalog
/// saved under older rules can say so instead of silently lacking things.
///
/// 1: the original rule set. 2: Unreal asset files are indexed. 3: archives
/// are read through their directory rather than loaded whole, so the ones over
/// the old 128MB byte cap are indexed instead of skipped -- 49 of them here,
/// holding 66,441 entries.
const scanRulesVersion = 3;

/// Settings key for the rules a persisted catalog was scanned under.
const catalogRulesKey = 'catalog.rules';

/// Settings key for the model clips are played on.
const animationCharacterKey = 'animation.character.path';

/// Settings key for what that character is wearing: attachment paths, one
/// per line.
const animationCharacterWornKey = 'animation.character.worn';

/// Settings key for that character's rig family.
///
/// Stored rather than looked up, because the filter is wanted before the
/// catalog has necessarily finished classifying, and re-deriving it would mean
/// importing the character at startup.
const animationCharacterRigKey = 'animation.character.rig';

/// The model animation clips are played on, and the clip preview's fallback.
///
/// Held here rather than threaded through the widget tree because a clip and
/// the character it plays on are selected in completely different places: you
/// pick the character once from a model's own preview, then click clips.
class AnimationCharacter {
  AnimationCharacter._();

  static final AnimationCharacter instance = AnimationCharacter._();

  /// Notifies when the choice changes, so an open clip preview re-poses.
  final ValueNotifier<String?> path = ValueNotifier<String?>(null);

  /// The chosen character's rig family, for the "works with this character"
  /// filter. Null until a character with a known rig is chosen.
  String? rigFamily;

  /// The chosen character's rig signature, which is what the filter really
  /// compares. Not persisted: it is read back from the catalog as the
  /// catalog loads, so it cannot survive a change to how signatures are
  /// computed, which is exactly what a stale copy would do.
  String? rigSignature;

  /// What the chosen character is wearing, as attachment asset paths.
  ///
  /// Kept with the character rather than with the preview so the clip
  /// preview can dress it the same way: a character chosen while wearing a
  /// helmet animates wearing the helmet.
  List<String> worn = const [];

  /// Bumps whenever [worn] changes, so an open clip preview re-dresses.
  final ValueNotifier<int> outfitRevision = ValueNotifier<int>(0);

  Future<void> load() async {
    try {
      path.value = await AssetAtlasDatabase.instance.readSetting(
        animationCharacterKey,
      );
      rigFamily = await AssetAtlasDatabase.instance.readSetting(
        animationCharacterRigKey,
      );
      final wornSetting = await AssetAtlasDatabase.instance.readSetting(
        animationCharacterWornKey,
      );
      worn = wornSetting == null || wornSetting.isEmpty
          ? const []
          : wornSetting.split('\n').where((p) => p.isNotEmpty).toList();
    } catch (error) {
      // A missing settings row is not worth failing startup over.
      fbxLog('Could not read the animation character: $error');
    }
  }

  Future<void> set(
    String? assetPath, {
    String? rig,
    String? signature,
    Iterable<String> wearing = const [],
  }) async {
    rigFamily = assetPath == null ? null : rig;
    rigSignature = assetPath == null ? null : signature;
    worn = assetPath == null ? const [] : List.unmodifiable(wearing);
    path.value = assetPath;
    outfitRevision.value += 1;
    try {
      await AssetAtlasDatabase.instance.writeSetting(
        animationCharacterKey,
        assetPath,
      );
      await AssetAtlasDatabase.instance.writeSetting(
        animationCharacterRigKey,
        rigFamily,
      );
      await AssetAtlasDatabase.instance.writeSetting(
        animationCharacterWornKey,
        worn.join('\n'),
      );
    } catch (error) {
      fbxLog('Could not save the animation character: $error');
    }
  }

  /// Re-reads the chosen character's rig family from the catalog.
  ///
  /// The family is kept here beside the path so the "works with my character"
  /// filter can answer without the catalog being consulted. That copy is
  /// written once, when the character is chosen, so a change to the rig rules
  /// -- and the backfill that follows one -- leaves it stale: a character
  /// stored `unreal` went on being filtered as `unreal` after the column
  /// said otherwise.
  Future<void> refreshRigFrom(Iterable<AssetItem> assets) async {
    final chosen = path.value;
    if (chosen == null) return;
    final key = normalizePathKey(chosen);
    for (final asset in assets) {
      if (normalizePathKey(asset.path) != key) continue;
      rigSignature = asset.rigSignature;
      final fresh = asset.rigFamily;
      if (fresh == null || fresh == rigFamily) return;
      rigFamily = fresh;
      try {
        await AssetAtlasDatabase.instance.writeSetting(
          animationCharacterRigKey,
          fresh,
        );
      } catch (error) {
        fbxLog('Could not save the refreshed character rig: $error');
      }
      return;
    }
  }

  /// Changes what the chosen character wears without changing the character.
  Future<void> setWorn(Iterable<String> wearing) async {
    worn = List.unmodifiable(wearing);
    outfitRevision.value += 1;
    try {
      await AssetAtlasDatabase.instance.writeSetting(
        animationCharacterWornKey,
        worn.join('\n'),
      );
    } catch (error) {
      fbxLog('Could not save the outfit: $error');
    }
  }
}

/// How a mesh's vertices follow a rig.
///
/// Emitted once with the character; a clip supplies only the bone matrices, so
/// posing is a weighted matrix blend per vertex and nothing else.
class SkinBinding {
  const SkinBinding({
    required this.boneNames,
    required this.bindInverse,
    required this.influences,
    required this.vertexSkin,
    this.bonePaths = const [],
    this.normalizeCenter = const Vec3(0, 0, 0),
    this.normalizeScale = 1,
  });

  /// Reads the `skin` object the importer emits. Null when absent or unusable.
  static SkinBinding? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final boneList = (json['bones'] as List<dynamic>?) ?? const [];
    if (boneList.isEmpty) return null;

    final names = <String>[];
    final paths = <String>[];
    final bind = Float32List(boneList.length * 12);
    for (var i = 0; i < boneList.length; i += 1) {
      final bone = boneList[i] as Map<String, dynamic>;
      names.add((bone['name'] ?? '').toString());
      paths.add((bone['path'] ?? '').toString());
      final matrix = (bone['bindInverse'] as List<dynamic>?) ?? const [];
      if (matrix.length != 12) return null;
      for (var j = 0; j < 12; j += 1) {
        bind[i * 12 + j] = (matrix[j] as num).toDouble();
      }
    }

    final rawInfluences = (json['vertices'] as List<dynamic>?) ?? const [];
    final influences = Float32List(rawInfluences.length);
    for (var i = 0; i < rawInfluences.length; i += 1) {
      influences[i] = (rawInfluences[i] as num).toDouble();
    }

    final rawVertexSkin = (json['vertexSkin'] as List<dynamic>?) ?? const [];
    final vertexSkin = Int32List(rawVertexSkin.length);
    for (var i = 0; i < rawVertexSkin.length; i += 1) {
      vertexSkin[i] = (rawVertexSkin[i] as num).toInt();
    }
    if (vertexSkin.isEmpty || influences.isEmpty) return null;

    final center = (json['normalizeCenter'] as List<dynamic>?) ?? const [];
    return SkinBinding(
      boneNames: names,
      bonePaths: paths,
      bindInverse: bind,
      influences: influences,
      vertexSkin: vertexSkin,
      normalizeCenter: center.length == 3
          ? Vec3(
              (center[0] as num).toDouble(),
              (center[1] as num).toDouble(),
              (center[2] as num).toDouble(),
            )
          : const Vec3(0, 0, 0),
      normalizeScale: (json['normalizeScale'] as num?)?.toDouble() ?? 1,
    );
  }

  final List<String> boneNames;

  /// Each bone's chain from the root, parallel to [boneNames].
  final List<String> bonePaths;

  /// The framing transform the importer applied to the vertices.
  ///
  /// Every mesh is recentred and rescaled into a unit box so the viewer can
  /// frame it, but the bind matrices are written against the file's own
  /// coordinates. The importer folds the inverse into [bindInverse], so a
  /// posed vertex comes out in file coordinates and has to be put back:
  /// `(p - normalizeCenter) * normalizeScale`. Skipping that step left a
  /// character's mesh 0.89m from its skeleton, which tore it apart.
  final Vec3 normalizeCenter;
  final double normalizeScale;

  /// Per bone, a column-major 3x4 taking a mesh vertex into bone space at the
  /// bind pose. The mesh's own geometry-to-world is already folded in, so it
  /// applies to the vertices as imported.
  final Float32List bindInverse;

  /// Four (bone, weight) pairs per skinned vertex, zero-weight padded.
  final Float32List influences;

  /// Per mesh vertex, an index into [influences] blocks, or -1.
  final Int32List vertexSkin;
}

/// Applies `matrix` (column-major 3x4) to a point.
Vec3 transformByMatrix(Float32List matrix, int offset, Vec3 point) {
  return Vec3(
    matrix[offset] * point.x +
        matrix[offset + 3] * point.y +
        matrix[offset + 6] * point.z +
        matrix[offset + 9],
    matrix[offset + 1] * point.x +
        matrix[offset + 4] * point.y +
        matrix[offset + 7] * point.z +
        matrix[offset + 10],
    matrix[offset + 2] * point.x +
        matrix[offset + 5] * point.y +
        matrix[offset + 8] * point.z +
        matrix[offset + 11],
  );
}

/// Inverts a column-major 3x4 affine matrix into `out` at `outOffset`.
///
/// Returns false and leaves `out` untouched when the matrix is singular,
/// which a degenerate bone can be.
bool invertMatrix(Float32List a, int aOffset, Float32List out, int outOffset) {
  final m00 = a[aOffset], m01 = a[aOffset + 1], m02 = a[aOffset + 2];
  final m10 = a[aOffset + 3], m11 = a[aOffset + 4], m12 = a[aOffset + 5];
  final m20 = a[aOffset + 6], m21 = a[aOffset + 7], m22 = a[aOffset + 8];
  final tx = a[aOffset + 9], ty = a[aOffset + 10], tz = a[aOffset + 11];

  // Columns are the basis vectors, so the determinant is their triple product.
  final det =
      m00 * (m11 * m22 - m12 * m21) -
      m10 * (m01 * m22 - m02 * m21) +
      m20 * (m01 * m12 - m02 * m11);
  if (det.abs() < 1e-12) return false;
  final inv = 1.0 / det;

  final i00 = (m11 * m22 - m12 * m21) * inv;
  final i01 = (m02 * m21 - m01 * m22) * inv;
  final i02 = (m01 * m12 - m02 * m11) * inv;
  final i10 = (m12 * m20 - m10 * m22) * inv;
  final i11 = (m00 * m22 - m02 * m20) * inv;
  final i12 = (m02 * m10 - m00 * m12) * inv;
  final i20 = (m10 * m21 - m11 * m20) * inv;
  final i21 = (m01 * m20 - m00 * m21) * inv;
  final i22 = (m00 * m11 - m01 * m10) * inv;

  out[outOffset] = i00;
  out[outOffset + 1] = i01;
  out[outOffset + 2] = i02;
  out[outOffset + 3] = i10;
  out[outOffset + 4] = i11;
  out[outOffset + 5] = i12;
  out[outOffset + 6] = i20;
  out[outOffset + 7] = i21;
  out[outOffset + 8] = i22;
  out[outOffset + 9] = -(i00 * tx + i10 * ty + i20 * tz);
  out[outOffset + 10] = -(i01 * tx + i11 * ty + i21 * tz);
  out[outOffset + 11] = -(i02 * tx + i12 * ty + i22 * tz);
  return true;
}

/// Multiplies two column-major 3x4 matrices into `out` at `outOffset`.
void multiplyMatrices(
  Float32List a,
  int aOffset,
  Float32List b,
  int bOffset,
  Float32List out,
  int outOffset,
) {
  for (var column = 0; column < 4; column += 1) {
    final bx = b[bOffset + column * 3];
    final by = b[bOffset + column * 3 + 1];
    final bz = b[bOffset + column * 3 + 2];
    // The fourth column is a point, so it picks up the translation; the first
    // three are directions and do not.
    final translate = column == 3 ? 1.0 : 0.0;
    for (var row = 0; row < 3; row += 1) {
      out[outOffset + column * 3 + row] =
          a[aOffset + row] * bx +
          a[aOffset + 3 + row] * by +
          a[aOffset + 6 + row] * bz +
          a[aOffset + 9 + row] * translate;
    }
  }
}

/// Characters shipped alongside a clip, any of which may be its reference.
///
/// Retargeting needs to know what the clip's rig looks like in the same
/// physical pose the character is bound in -- both T-posed, in practice. A
/// clip file cannot supply that: its own rest pose is wherever the animator
/// left the rig, which for a locomotion pack is a standing idle.
///
/// An animation pack ships a character on its own rig for exactly this reason,
/// so references are looked for beside the clip, in the same archive. There
/// can be more than one: the base locomotion pack ships clips for two rig
/// families side by side with a character for each. Picking the wrong one
/// corrects against a rig the clip was never authored for, which mangles the
/// result as thoroughly as no correction at all -- so the caller measures each
/// against the clip rather than guessing from the name.
///
/// Nothing here reads a folder name. This used to require `/character` in the
/// path, which is a convention of two packs rather than a fact about files;
/// what a file *is* comes from the importer instead. A clip cannot be its own
/// reference (`modelKind`), and a rig of a different family cannot either
/// (`rigFamily`, from the marker bones). Both are content, and both are
/// permissive when unknown: a file the catalog has not probed yet is offered
/// rather than hidden, because hiding it would assert something not known.
List<AssetItem> findClipReferenceCharacters(
  String clipPath,
  List<AssetItem> allAssets, {
  RigFamily? clipRig,
}) {
  AssetItem? clipAsset;
  for (final asset in allAssets) {
    if (normalizePathKey(asset.path) == normalizePathKey(clipPath)) {
      clipAsset = asset;
      break;
    }
  }
  final clipContainer = clipAsset == null
      ? assetContainerKeyOf(path: clipPath, sourceRoot: parentPath(clipPath))
      : assetContainerKey(clipAsset);

  final candidates = <AssetItem>[];
  for (final asset in allAssets) {
    if (asset.ext != 'fbx') continue;
    if (normalizePathKey(asset.path) == normalizePathKey(clipPath)) continue;
    if (assetContainerKey(asset) != clipContainer) continue;
    // A clip has no mesh and no bind pose, so it cannot stand in for one.
    if (asset.modelKind == 'animation') continue;
    // Can this character be driven by the clip, not is it spelt the same.
    // Everything here is already in the clip's own container, which is what
    // an unnamed rig is matched by, so both containers are that one.
    if (clipRig != null &&
        clipRig != RigFamily.none &&
        asset.rigFamily != null &&
        !rigFamiliesCompatible(
          rigFamilyByName(asset.rigFamily),
          clipRig,
          containerA: clipContainer,
          containerB: clipContainer,
        )) {
      continue;
    }
    candidates.add(asset);
  }

  // If the catalog knows of a rigged character here, those are the answer and
  // the rest are noise. Falling back to unprobed files only when it does not
  // matters on a cold catalog: an animation pack holds two characters and
  // seven hundred clips, and until the clips are classified they are
  // indistinguishable by anything but their contents. Ranked in, they would
  // have filled the list before the alphabet reached the characters.
  final known = candidates
      .where((asset) => _referenceRank(asset) == 0)
      .toList();
  final chosen = known.isNotEmpty
      ? known
      : candidates.where((asset) => _referenceRank(asset) == 1).toList();

  // By path, so ties do not depend on scan order.
  chosen.sort(
    (a, b) => normalizePathKey(a.path).compareTo(normalizePathKey(b.path)),
  );
  return chosen.length > maxReferenceCandidates
      ? chosen.sublist(0, maxReferenceCandidates)
      : chosen;
}

/// The separator [normalizePathKey] leaves behind, whatever went in.
const pathKeySeparator = '\\';

/// The archive or pack folder a file belongs to.
///
/// Two files share a container when they came out of the same zip, or out of
/// the same top-level folder under a scanned source root. That folder is what
/// a downloaded pack unzips to, so it is the loose-file counterpart of an
/// archive -- and the unit a clip's reference character has to be found in.
/// Scoping loose files to the clip's own directory instead put a pack's
/// animation folder and its character folder in different worlds, so a
/// reference that was found inside a zip went missing once the same pack was
/// unpacked on disk.
String assetContainerKey(AssetItem asset) =>
    assetContainerKeyOf(path: asset.path, sourceRoot: asset.sourceRoot);

/// [assetContainerKey] for a path with no catalog entry to read a root from.
String assetContainerKeyOf({required String path, required String sourceRoot}) {
  final zip = parseZipVirtualPath(path);
  if (zip != null) return normalizePathKey(zip.zipPath);

  final root = normalizePathKey(sourceRoot);
  final full = normalizePathKey(path);
  if (root.isEmpty || !full.startsWith(root)) return full;

  final rest = full
      .substring(root.length)
      .split(pathKeySeparator)
      .where((segment) => segment.isNotEmpty);
  // A file sitting directly in the source root has no pack folder of its own.
  if (rest.length <= 1) return root;
  return '$root$pathKeySeparator${rest.first}';
}

/// How many candidate references are worth importing to measure.
///
/// Each one is a full FBX import. An animation pack holds two characters and
/// hundreds of clips, so the real list is short; the cap only bounds a pack
/// laid out in some way not seen here.
const maxReferenceCandidates = 12;

/// Sorts a known character rig ahead of an unprobed file ahead of a prop.
int _referenceRank(AssetItem asset) {
  if (asset.rigFamily == null) return 1;
  return rigFamilyByName(asset.rigFamily) == RigFamily.none ? 2 : 0;
}

/// Transfers a clip's pose onto a character whose rig holds its bones at
/// different angles.
///
/// Two Synty rigs can share every bone name, every parent and the whole
/// hierarchy and still be incompatible: the newer character packs re-oriented
/// the joint axes, so `Hand_L` points 169 degrees away from where the older
/// animation rig puts it. Applying a clip's bone transforms directly to such a
/// character tears the mesh apart.
///
/// The fix is to work in each bone's *local* frame and go through a reference
/// pose. For every bone, `correction` is the constant that takes the reference
/// rig's local frame to the character's own bind:
///
///     correction = inverse(referenceLocal) * characterBindLocal
///     characterLocal(t) = clipLocal(t) * correction
///
/// At the reference pose the correction cancels and the character stands in
/// its bind, which is what makes this safe: a rig it cannot interpret comes
/// out unposed rather than mangled.
///
/// [sourceReference] is the clip rig's own rest pose unless a better one is
/// supplied. A reference in the same *physical* pose as the character's bind
/// (both T-posed, say) makes the character adopt the clip's pose; the clip's
/// own rest, which for a locomotion pack is a standing idle, makes it perform
/// the clip's motion starting from its bind.
class RetargetPlan {
  RetargetPlan._(
    this._rotation,
    this._deltaToBind,
    this._bindOffset,
    this._referenceOffset,
    this._bindLocal,
    this._clipBone,
    this._clipParents,
    this._parent,
    this._order,
    this._motionScale,
  );

  /// Builds the plan once for a character and clip; it does not change frame
  /// to frame, and computing it per frame would dominate playback.
  ///
  /// Two things are carried over from the clip and nothing else: how far each
  /// bone has turned in the world since the reference's rest, and how far it
  /// has slid from its reference offset. The character keeps its own bone
  /// lengths, because they are its proportions, not the animator's.
  ///
  /// Returns null when the character carries no rest pose to correct against.
  static RetargetPlan? build({
    required SkeletonAnimation characterRest,
    required SkeletonAnimation clip,
    SkeletonAnimation? sourceReference,
  }) {
    final bind = characterRest.rest ?? characterRest.positions.firstOrNull;
    if (bind == null) return null;
    // The reference may be a different rig from the clip -- that is the point
    // of supplying one -- so it carries its own bone list to look up in.
    final referenceRig = sourceReference ?? clip;
    final reference = referenceRig.rest;
    if (reference == null) return null;

    final bones = characterRest.bones;
    final count = bones.length;
    final parent = Int32List(count);
    final clipBone = Int32List(count);
    final rotation = Float32List(count * 9);
    final deltaToBind = Float32List(count * 9);
    final bindOffset = Float32List(count * 3);
    final referenceOffset = Float32List(count * 3);
    final bindLocal = Float32List(count * 12);

    // Parents before children, so a bone's world transform is ready when its
    // children need it.
    final order = Int32List(count);
    var filled = 0;
    final placed = List<bool>.filled(count, false);
    void visit(int index) {
      if (placed[index]) return;
      final up = bones[index].parent;
      if (up >= 0 && up < count) visit(up);
      placed[index] = true;
      order[filled++] = index;
    }

    for (var i = 0; i < count; i += 1) {
      visit(i);
    }

    final scratch = Float32List(12);
    final left = Float32List(9);
    final right = Float32List(9);
    for (var i = 0; i < count; i += 1) {
      parent[i] = bones[i].parent;

      // The character's own local frame, kept whole for bones the clip does
      // not drive and mined for the bone offset for the ones it does.
      _localOf(bind, i, parent[i], scratch, 0);
      for (var j = 0; j < 12; j += 1) {
        bindLocal[i * 12 + j] = scratch[j];
      }
      for (var j = 0; j < 3; j += 1) {
        bindOffset[i * 3 + j] = scratch[9 + j];
      }

      final k = clip.indexOfBone(bones[i].name, path: bones[i].path);
      final r = identical(referenceRig, clip)
          ? k
          : referenceRig.indexOfBone(bones[i].name, path: bones[i].path);
      // Both halves are needed: the clip says where the bone is now, the
      // reference says where it started. Without either, the bone stays at
      // its bind rather than being driven from a frame that means nothing.
      clipBone[i] = k >= 0 && r >= 0 ? k : -1;
      if (clipBone[i] < 0) continue;

      final referenceParent = referenceRig.bones[r].parent;
      _localOf(reference, r, referenceParent, scratch, 0);
      for (var j = 0; j < 3; j += 1) {
        referenceOffset[i * 3 + j] = scratch[9 + j];
      }

      // Undo the reference's world rotation and apply this rig's bind. What
      // is left multiplies onto the clip's world rotation at playback, so a
      // rig whose bones point along different axes -- Synty's character packs
      // cycle x, y and z against the animation rig -- still turns correctly.
      _transposeRotation(reference, r * 12, left, 0);
      _multiplyRotations(left, 0, bind, i * 12, rotation, i * 9);

      // A bone's slide is measured in the reference's parent frame. This
      // rig's parent frame is turned differently, so the slide is carried
      // across before it is added to a bind offset that lives here.
      if (parent[i] >= 0) {
        _transposeRotation(bind, parent[i] * 12, left, 0);
      } else {
        _identityRotation(left, 0);
      }
      if (referenceParent >= 0) {
        for (var j = 0; j < 9; j += 1) {
          right[j] = reference[referenceParent * 12 + j];
        }
      } else {
        _identityRotation(right, 0);
      }
      _multiplyRotations(left, 0, right, 0, deltaToBind, i * 9);
    }

    final clipParents = Int32List(clip.bones.length);
    for (var i = 0; i < clip.bones.length; i += 1) {
      clipParents[i] = clip.bones[i].parent;
    }

    return RetargetPlan._(
      rotation,
      deltaToBind,
      bindOffset,
      referenceOffset,
      bindLocal,
      clipBone,
      clipParents,
      parent,
      order,
      _rigHeight(bind, count) / math.max(1e-6, _rigHeight(reference, referenceRig.bones.length)),
    );
  }

  final Float32List _rotation;
  final Float32List _deltaToBind;
  final Float32List _bindOffset;
  final Float32List _referenceOffset;
  final Float32List _bindLocal;
  final Int32List _clipBone;
  final Int32List _clipParents;
  final Int32List _parent;
  final Int32List _order;

  /// How much taller this character is than the rig the clip was authored on.
  ///
  /// Only translation is scaled by it. A short character taking a stride
  /// measured on a tall one should cover proportionally less ground, and its
  /// hips should rise and fall proportionally less.
  final double _motionScale;

  int get boneCount => _clipBone.length;

  /// The character's bone world transforms for one frame of the clip.
  Float32List worldForFrame(
    SkeletonAnimation clip,
    int frame,
    Float32List out,
  ) {
    if (frame < 0 || frame >= clip.frameCount) return out;
    final frameData = clip.positions[frame];
    final local = Float32List(12);
    final scratch = Float32List(12);

    for (final index in _order) {
      final k = _clipBone[index];
      final up = _parent[index];

      if (k < 0) {
        for (var j = 0; j < 12; j += 1) {
          local[j] = _bindLocal[index * 12 + j];
        }
        if (up < 0 || up >= boneCount) {
          for (var j = 0; j < 12; j += 1) {
            out[index * 12 + j] = local[j];
          }
        } else {
          multiplyMatrices(out, up * 12, local, 0, out, index * 12);
        }
        continue;
      }

      // Orientation comes from the clip, in world space, which is the one
      // frame both rigs agree on.
      _multiplyRotations(frameData, k * 12, _rotation, index * 9, out, index * 12);

      // Position is this rig's own bone offset, plus whatever the clip slid
      // the bone by. For every bone but the hips that slide is zero, which is
      // exactly why bone lengths survive.
      _localOf(frameData, k, _clipParents[k], scratch, 0);
      final sx = (scratch[9] - _referenceOffset[index * 3]) * _motionScale;
      final sy = (scratch[10] - _referenceOffset[index * 3 + 1]) * _motionScale;
      final sz = (scratch[11] - _referenceOffset[index * 3 + 2]) * _motionScale;
      final d = index * 9;
      final ox =
          _bindOffset[index * 3] +
          _deltaToBind[d] * sx +
          _deltaToBind[d + 3] * sy +
          _deltaToBind[d + 6] * sz;
      final oy =
          _bindOffset[index * 3 + 1] +
          _deltaToBind[d + 1] * sx +
          _deltaToBind[d + 4] * sy +
          _deltaToBind[d + 7] * sz;
      final oz =
          _bindOffset[index * 3 + 2] +
          _deltaToBind[d + 2] * sx +
          _deltaToBind[d + 5] * sy +
          _deltaToBind[d + 8] * sz;

      if (up < 0 || up >= boneCount) {
        out[index * 12 + 9] = ox;
        out[index * 12 + 10] = oy;
        out[index * 12 + 11] = oz;
      } else {
        final p = up * 12;
        out[index * 12 + 9] =
            out[p] * ox + out[p + 3] * oy + out[p + 6] * oz + out[p + 9];
        out[index * 12 + 10] =
            out[p + 1] * ox + out[p + 4] * oy + out[p + 7] * oz + out[p + 10];
        out[index * 12 + 11] =
            out[p + 2] * ox + out[p + 5] * oy + out[p + 8] * oz + out[p + 11];
      }
    }
    return out;
  }
}

/// The vertical span of a packed rig, used to scale one rig's motion onto
/// another. Zero for a rig of one bone, which the caller guards against.
double _rigHeight(Float32List world, int bones) {
  if (bones <= 0) return 0;
  var low = world[10];
  var high = low;
  for (var i = 1; i < bones; i += 1) {
    final y = world[i * 12 + 10];
    if (y < low) low = y;
    if (y > high) high = y;
  }
  return high - low;
}

/// Writes the identity into a column-major 3x3 at `outOffset`.
void _identityRotation(Float32List out, int outOffset) {
  for (var j = 0; j < 9; j += 1) {
    out[outOffset + j] = j % 4 == 0 ? 1 : 0;
  }
}

/// Transposes the 3x3 rotation block of a matrix into `out`.
///
/// These blocks are orthonormal, so the transpose is the inverse and there is
/// no determinant to check.
void _transposeRotation(Float32List a, int aOffset, Float32List out, int outOffset) {
  for (var column = 0; column < 3; column += 1) {
    for (var row = 0; row < 3; row += 1) {
      out[outOffset + column * 3 + row] = a[aOffset + row * 3 + column];
    }
  }
}

/// Multiplies the 3x3 rotation blocks of two matrices into `out`.
///
/// Offsets are free so this can read the rotation out of a 3x4 in place: a
/// bone's frame data and a bone's world transform both begin with one.
void _multiplyRotations(
  Float32List a,
  int aOffset,
  Float32List b,
  int bOffset,
  Float32List out,
  int outOffset,
) {
  for (var column = 0; column < 3; column += 1) {
    final bx = b[bOffset + column * 3];
    final by = b[bOffset + column * 3 + 1];
    final bz = b[bOffset + column * 3 + 2];
    for (var row = 0; row < 3; row += 1) {
      out[outOffset + column * 3 + row] =
          a[aOffset + row] * bx +
          a[aOffset + 3 + row] * by +
          a[aOffset + 6 + row] * bz;
    }
  }
}

/// Reduces a world transform to its parent-relative form.
void _localOf(
  Float32List world,
  int bone,
  int parent,
  Float32List out,
  int outOffset,
) {
  if (parent < 0) {
    for (var j = 0; j < 12; j += 1) {
      out[outOffset + j] = world[bone * 12 + j];
    }
    return;
  }
  final inverse = Float32List(12);
  if (!invertMatrix(world, parent * 12, inverse, 0)) {
    for (var j = 0; j < 12; j += 1) {
      out[outOffset + j] = world[bone * 12 + j];
    }
    return;
  }
  multiplyMatrices(inverse, 0, world, bone * 12, out, outOffset);
}

/// Above this many degrees apart, a clip's bone transforms cannot be applied
/// to a character directly.
///
/// The older Synty character rig sits about 19 degrees from the animation rig
/// and poses correctly; the newer packs sit at 89 and tear apart. Forty is
/// clear of both.
const maxDirectPoseAngle = 40.0;

/// How far apart two rigs hold the same bones, in degrees.
///
/// Near zero means the clip's transforms can be used directly. The older Synty
/// character rig sits about 26 degrees from the animation rig; the newer packs
/// sit at 89, which is what tore the mesh apart when posed directly.
double rigAxisDifference(
  SkeletonAnimation characterRest,
  SkeletonAnimation clip,
) {
  final bind = characterRest.rest ?? characterRest.positions.firstOrNull;
  final reference = clip.rest;
  if (bind == null || reference == null) return 0;

  final angles = <double>[];
  for (var i = 0; i < characterRest.bones.length; i += 1) {
    final bone = characterRest.bones[i];
    final k = clip.indexOfBone(bone.name, path: bone.path);
    if (k < 0) continue;
    // The x column of each frame, compared as directions.
    var ax = bind[i * 12], ay = bind[i * 12 + 1], az = bind[i * 12 + 2];
    var bx = reference[k * 12], by = reference[k * 12 + 1];
    var bz = reference[k * 12 + 2];
    final la = math.sqrt(ax * ax + ay * ay + az * az);
    final lb = math.sqrt(bx * bx + by * by + bz * bz);
    if (la < 1e-9 || lb < 1e-9) continue;
    ax /= la;
    ay /= la;
    az /= la;
    bx /= lb;
    by /= lb;
    bz /= lb;
    final dot = (ax * bx + ay * by + az * bz).clamp(-1.0, 1.0);
    angles.add(math.acos(dot) * 180 / math.pi);
  }
  // No shared bones is not a perfect match, it is no comparison at all.
  // Returning zero here made a rig with nothing in common look like the best
  // possible reference, which is how a Sidekick character got chosen to
  // correct a Polygon clip.
  if (angles.isEmpty || !rigMatch(characterRest, clip)) {
    return double.infinity;
  }
  angles.sort();
  return angles[angles.length ~/ 2];
}

/// How many bones two rigs must share before they can be compared at all.
const minimumRigOverlap = 4;

/// How much of a character's rig a clip must name once case is folded.
///
/// A count is no longer enough on its own. Exactly, a Polygon rig and a
/// Sidekick rig share zero bone names; folded, a character shares a median
/// 27% of its bones with the *wrong* family's rig -- `Spine_01` against
/// `spine_01`, `Head` against `head` -- which is more than four bones. So the
/// folded test is a share of the character's own rig, not a tally.
///
/// Measured over 800 rigged characters against the 12 distinct clip rigs in
/// the library: at 0.5, 786 characters match their right rig and 6 match a
/// wrong one; at 0.4 it is 786 and 8. Hence 0.5.
const minimumRigMatchFraction = 0.5;

/// How many bones a character's rig shares with a clip.
///
/// The Synty families do not overlap at all -- Polygon has 52 bones, Sidekick
/// 121, and not one name in common -- so this separates "a different pose of
/// the same rig" from "a different rig entirely".
int rigBoneOverlap(SkeletonAnimation rig, SkeletonAnimation clip) {
  var shared = 0;
  for (final bone in rig.bones) {
    if (clip.indexOfBone(bone.name, path: bone.path) >= 0) shared += 1;
  }
  return shared;
}

/// How many of a rig's bones the clip names exactly, and how many once case
/// is folded. The folded figure includes the exact one.
({int exact, int folded}) rigBoneMatches(
  SkeletonAnimation rig,
  SkeletonAnimation clip,
) {
  var exact = 0;
  var folded = 0;
  for (final bone in rig.bones) {
    if (clip.indexOfBone(bone.name, path: bone.path, foldCase: false) >= 0) {
      exact += 1;
      folded += 1;
      continue;
    }
    if (clip.indexOfBone(bone.name, path: bone.path) >= 0) folded += 1;
  }
  return (exact: exact, folded: folded);
}

/// Whether a clip may drive a character at all, given how much of the
/// character's rig the clip names.
///
/// The one place this is decided, in the one form both callers can reach:
/// [rigMatch] counts with the bones in memory and their paths, and
/// [rigMatchNames] counts from two lists of names out of the catalog. Two
/// rules, either of which is enough:
///
///  * [minimumRigOverlap] bones matched **exactly** -- this is the rule as it
///    was before case was folded, kept verbatim so that nothing which pairs
///    today stops pairing;
///  * or [minimumRigMatchFraction] of the character's bones matched once case
///    is folded, which is what lets the War Robot's `Pelvis` be driven by a
///    clip's `pelvis` while keeping a Polygon rig away from Sidekick clips.
bool rigMatchFromCounts({
  required int characterBones,
  required int exact,
  required int folded,
}) {
  if (characterBones <= 0) return false;
  if (exact >= minimumRigOverlap) return true;
  return folded / characterBones >= minimumRigMatchFraction;
}

/// [rigMatchFromCounts] for two loaded skeletons.
bool rigMatch(SkeletonAnimation character, SkeletonAnimation clip) {
  final matches = rigBoneMatches(character, clip);
  return rigMatchFromCounts(
    characterBones: character.bones.length,
    exact: matches.exact,
    folded: matches.folded,
  );
}

/// How many of a character's bone names a clip names, exactly and folded.
///
/// The catalog's form of [rigBoneMatches]: two lists of names, no paths, no
/// geometry. Paths can only rescue a bone that names alone would miss, so
/// this is the conservative count of the two.
({int exact, int folded}) rigNameMatches(
  List<String> characterBones,
  List<String> clipBones,
) {
  final clipExact = clipBones.toSet();
  final clipFolded = {for (final name in clipBones) name.toLowerCase()};
  var exact = 0;
  var folded = 0;
  for (final bone in characterBones) {
    if (clipExact.contains(bone)) {
      exact += 1;
      folded += 1;
      continue;
    }
    if (clipFolded.contains(bone.toLowerCase())) folded += 1;
  }
  return (exact: exact, folded: folded);
}

/// [rigMatchFromCounts] for two rigs known only by their bone names, which is
/// what a rig signature carries.
bool rigMatchNames(List<String> characterBones, List<String> clipBones) {
  final matches = rigNameMatches(characterBones, clipBones);
  return rigMatchFromCounts(
    characterBones: characterBones.length,
    exact: matches.exact,
    folded: matches.folded,
  );
}

/// Poses a character's vertices into a packed buffer.
///
/// The buffer form exists because animation calls this every frame: returning
/// a `List<Vec3>` allocates one object per vertex, and at 14,688 vertices and
/// 30fps that is half a million short-lived objects a second.
///
/// [out] must hold `character.vertices.length * 3` floats; it is returned for
/// convenience so callers can keep one buffer alive across frames.
Float32List poseSkinnedPositions({
  required MeshModel character,
  required SkeletonAnimation clip,
  required int frame,
  required Float32List out,
  RetargetPlan? plan,
  Float32List? boneWorld,
}) {
  countUiStage('skinning');
  final vertices = character.vertices;
  final skin = character.skin;
  if (skin == null || frame < 0 || frame >= clip.frameCount) {
    for (var v = 0; v < vertices.length; v += 1) {
      out[v * 3] = vertices[v].x;
      out[v * 3 + 1] = vertices[v].y;
      out[v * 3 + 2] = vertices[v].z;
    }
    return out;
  }

  final boneCount = skin.boneNames.length;
  final skinMatrices = Float32List(boneCount * 12);
  final usable = List<bool>.filled(boneCount, false);

  // Two ways to get a bone's animated transform. A retarget plan corrects for
  // rigs that hold their bones at different angles; without one the clip's
  // transforms are used directly, which is right only when both rigs agree.
  final rest = character.skeleton;
  if (plan != null && boneWorld != null && rest != null) {
    plan.worldForFrame(clip, frame, boneWorld);
    for (var i = 0; i < boneCount; i += 1) {
      final bone = rest.indexOfBone(
        skin.boneNames[i],
        path: i < skin.bonePaths.length ? skin.bonePaths[i] : null,
      );
      if (bone < 0) continue;
      multiplyMatrices(
        boneWorld,
        bone * 12,
        skin.bindInverse,
        i * 12,
        skinMatrices,
        i * 12,
      );
      usable[i] = true;
    }
  } else {
    final clipFrame = clip.positions[frame];
    for (var i = 0; i < boneCount; i += 1) {
      final clipBone = clip.indexOfBone(
        skin.boneNames[i],
        path: i < skin.bonePaths.length ? skin.bonePaths[i] : null,
      );
      if (clipBone < 0) continue;
      multiplyMatrices(
        clipFrame,
        clipBone * 12,
        skin.bindInverse,
        i * 12,
        skinMatrices,
        i * 12,
      );
      usable[i] = true;
    }
  }

  for (var v = 0; v < vertices.length; v += 1) {
    final vertex = vertices[v];
    final block = v < skin.vertexSkin.length ? skin.vertexSkin[v] : -1;
    var x = 0.0;
    var y = 0.0;
    var z = 0.0;
    var total = 0.0;
    if (block >= 0) {
      for (var k = 0; k < 4; k += 1) {
        final base = block * 8 + k * 2;
        if (base + 1 >= skin.influences.length) break;
        final weight = skin.influences[base + 1];
        if (weight <= 0) continue;
        final bone = skin.influences[base].toInt();
        if (bone < 0 || bone >= boneCount || !usable[bone]) continue;
        final offset = bone * 12;
        x +=
            (skinMatrices[offset] * vertex.x +
                skinMatrices[offset + 3] * vertex.y +
                skinMatrices[offset + 6] * vertex.z +
                skinMatrices[offset + 9]) *
            weight;
        y +=
            (skinMatrices[offset + 1] * vertex.x +
                skinMatrices[offset + 4] * vertex.y +
                skinMatrices[offset + 7] * vertex.z +
                skinMatrices[offset + 10]) *
            weight;
        z +=
            (skinMatrices[offset + 2] * vertex.x +
                skinMatrices[offset + 5] * vertex.y +
                skinMatrices[offset + 8] * vertex.z +
                skinMatrices[offset + 11]) *
            weight;
        total += weight;
      }
    }
    // A vertex with no usable influence keeps its bind position; collapsing it
    // to the origin would drag a spike across the model.
    if (total > 0) {
      // Back into the viewer's framing; see SkinBinding.normalizeCenter.
      out[v * 3] = (x / total - skin.normalizeCenter.x) * skin.normalizeScale;
      out[v * 3 + 1] =
          (y / total - skin.normalizeCenter.y) * skin.normalizeScale;
      out[v * 3 + 2] =
          (z / total - skin.normalizeCenter.z) * skin.normalizeScale;
    } else {
      out[v * 3] = vertex.x;
      out[v * 3 + 1] = vertex.y;
      out[v * 3 + 2] = vertex.z;
    }
  }
  return out;
}

/// Poses a character's vertices with one frame of a clip.
///
/// Convenience wrapper over [poseSkinnedPositions] for callers that want a
/// vertex list rather than a packed buffer; playback uses the buffer form.
List<Vec3> poseSkinnedVertices({
  required MeshModel character,
  required SkeletonAnimation clip,
  required int frame,
  RetargetPlan? plan,
}) {
  if (character.skin == null || frame < 0 || frame >= clip.frameCount) {
    return character.vertices;
  }
  final packed = poseSkinnedPositions(
    character: character,
    clip: clip,
    frame: frame,
    out: Float32List(character.vertices.length * 3),
    plan: plan,
    boneWorld: plan == null
        ? null
        : Float32List((character.skeleton?.bones.length ?? 0) * 12),
  );
  return [
    for (var v = 0; v < character.vertices.length; v += 1)
      Vec3(packed[v * 3], packed[v * 3 + 1], packed[v * 3 + 2]),
  ];
}

/// One bone of a rig: a name, and where it hangs.
class SkeletonBone {
  const SkeletonBone({
    required this.name,
    required this.parent,
    this.path = '',
  });

  final String name;

  /// The chain from the root, "Hips/Spine_01/Clavicle_L/...".
  ///
  /// Bone names repeat within a rig -- both hands carry a `Finger_03` -- so
  /// the path is the reliable key when joining two rigs.
  final String path;

  /// Index into the owning [SkeletonAnimation.bones], or -1 for a root.
  final int parent;
}

/// Strips the suffix the importer adds to distinguish same-named bones.
///
/// These rigs name both hands' bones identically -- `IndexFinger_01` appears
/// under `Hand_L` and `Hand_R` -- and ufbx renames whichever it meets second
/// to `IndexFinger_01_1`. Which one that is depends on node order, and node
/// order differs between a character file and a clip file: one file's
/// `Hand_R/IndexFinger_01_1` is the other's `Hand_R/IndexFinger_01`.
///
/// Only a single trailing digit is removed. Synty's own numbering is
/// two digits (`Spine_01`, `IndexFinger_02`), so it survives, while the
/// importer's `_1` does not. The parent chain still separates left from
/// right, which is the whole reason paths beat names here.
String normalizeBonePath(String path) {
  if (path.isEmpty) return path;
  return path
      .split('/')
      .map((segment) {
        final match = RegExp(r'^(.*[^_])_[0-9]$').firstMatch(segment);
        return match == null ? segment : match.group(1)!;
      })
      .join('/');
}

/// The answer for a folded key that two differently-spelled bones share.
///
/// Matches nothing. Guessing which of the two was meant would drive a limb
/// from the wrong joint, and a wrong pose is worse than a bind pose. Not seen
/// in this library -- folding case merged no two distinct names in 1,024
/// skeletons -- and handled anyway.
const int _ambiguousBone = -2;

/// Folded-case lookup tables, built once per skeleton on first use.
///
/// `indexOfBone` is called per bone inside loops: `rigAxisDifference` calls it
/// for every bone of a character every time a plan is built, and
/// `rigBoneOverlap` once per bone of a rig. A folded step that scanned the
/// bone list or lower-cased in the loop would be paid thousands of times per
/// clip. [SkeletonAnimation] has a `const` constructor and so cannot hold a
/// lazily built field; these hang off the object instead, the same pattern as
/// `_sceneNames`.
final Expando<Map<String, int>> _foldedBoneNames = Expando<Map<String, int>>(
  'folded bone names',
);
final Expando<Map<String, int>> _foldedBonePaths = Expando<Map<String, int>>(
  'folded bone paths',
);

Map<String, int> _foldedBoneNamesOf(SkeletonAnimation skeleton) {
  final known = _foldedBoneNames[skeleton];
  if (known != null) return known;
  final table = _foldTable(skeleton.bones.map((bone) => bone.name));
  _foldedBoneNames[skeleton] = table;
  return table;
}

Map<String, int> _foldedBonePathsOf(SkeletonAnimation skeleton) {
  final known = _foldedBonePaths[skeleton];
  if (known != null) return known;
  final table = _foldTable(
    skeleton.bones.map((bone) => normalizeBonePath(bone.path)),
  );
  _foldedBonePaths[skeleton] = table;
  return table;
}

/// Lower-cased key to index, or [_ambiguousBone] where two *different*
/// spellings collide.
///
/// The same spelling appearing twice is not ambiguity: the exact pass above
/// already answers it, and folding never gets asked.
Map<String, int> _foldTable(Iterable<String> values) {
  final table = <String, int>{};
  final firstSpelling = <String, String>{};
  var index = 0;
  for (final value in values) {
    final key = value.toLowerCase();
    final seen = firstSpelling[key];
    if (seen == null) {
      firstSpelling[key] = value;
      table[key] = index;
    } else if (seen != value) {
      table[key] = _ambiguousBone;
    }
    index += 1;
  }
  return table;
}

/// A rig and the motion sampled onto it.
///
/// Positions only, in world space, one sample per frame. That is everything a
/// stick-figure preview draws, and it means no curve evaluation or parent
/// composition happens in Dart -- ufbx did both when the file was imported.
class SkeletonAnimation {
  const SkeletonAnimation({
    required this.bones,
    required this.positions,
    required this.frameRate,
    this.rest,
  });

  /// Reads the `skeleton` object the importer emits. Null when absent.
  static SkeletonAnimation? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final boneList = (json['bones'] as List<dynamic>?) ?? const [];
    if (boneList.isEmpty) return null;

    final bones = [
      for (final entry in boneList)
        SkeletonBone(
          name: ((entry as Map<String, dynamic>)['name'] ?? '').toString(),
          parent: (entry['parent'] as num?)?.toInt() ?? -1,
          path: (entry['path'] ?? '').toString(),
        ),
    ];

    final frameList = (json['frames'] as List<dynamic>?) ?? const [];
    final stride = bones.length * ((json['stride'] as num?)?.toInt() ?? 12);
    final positions = <Float32List>[];
    for (final frame in frameList) {
      final values = frame as List<dynamic>;
      // A frame that does not match the bone count cannot be indexed safely.
      if (values.length != stride) continue;
      final packed = Float32List(stride);
      for (var i = 0; i < stride; i += 1) {
        packed[i] = (values[i] as num).toDouble();
      }
      positions.add(packed);
    }
    if (positions.isEmpty) return null;

    final restValues = (json['rest'] as List<dynamic>?) ?? const [];
    Float32List? rest;
    if (restValues.length == stride) {
      rest = Float32List(stride);
      for (var i = 0; i < stride; i += 1) {
        rest[i] = (restValues[i] as num).toDouble();
      }
    }

    return SkeletonAnimation(
      bones: bones,
      positions: positions,
      frameRate: (json['frameRate'] as num?)?.toDouble() ?? 30,
      rest: rest,
    );
  }

  final List<SkeletonBone> bones;

  /// One entry per frame, each `bones.length * 12` floats: a column-major
  /// 3x4 world matrix per bone. The last three are the bone's position, which
  /// is all the stick-figure view reads.
  final List<Float32List> positions;
  final double frameRate;

  /// The rig's own rest pose, unevaluated, as `bones.length * 12` floats.
  ///
  /// Two rigs can share every bone name and still hold those bones at
  /// different angles. Transferring a pose between them needs each rig's own
  /// rest as the reference, which is what this is.
  final Float32List? rest;

  int get frameCount => positions.length;

  /// The world position of one bone in one frame.
  ({double x, double y, double z}) bonePosition(int frame, int bone) {
    final values = positions[frame];
    final base = bone * 12;
    return (x: values[base + 9], y: values[base + 10], z: values[base + 11]);
  }

  /// The bone of this rig with the given name, or -1.
  ///
  /// Names are how a clip and a character are joined. Synty rigs share them,
  /// but not always their case: `SK_Chr_BR_War_Robot_01.fbx` carries `Pelvis`,
  /// `Thigh_L` and `Hand_L` beside `spine_01` and `calf_l`, while the
  /// Sidekick clips in the same library write every one of them lower-case.
  /// Nine joints of that character differ from its clips by case alone --
  /// hips, legs, feet, arms and hands -- so a walk clip moved its spine and
  /// left its legs in the bind pose.
  ///
  /// Order is the whole safety argument: the three exact forms are tried
  /// first and unchanged, so every lookup that resolves today resolves to the
  /// same index. Folding runs only after all three have failed.
  ///
  /// [foldCase] false stops after the exact forms, which is how `rigMatch`
  /// counts what matched exactly and what only matched folded.
  int indexOfBone(String name, {String? path, bool foldCase = true}) {
    if (path != null && path.isNotEmpty) {
      for (var i = 0; i < bones.length; i += 1) {
        if (bones[i].path == path) return i;
      }
      // The same rig can be numbered differently in two files, so compare
      // again with the importer's duplicate suffixes removed.
      final wanted = normalizeBonePath(path);
      for (var i = 0; i < bones.length; i += 1) {
        if (normalizeBonePath(bones[i].path) == wanted) return i;
      }
    }
    // Last resort. A bare name is ambiguous in these rigs -- both hands carry
    // an `IndexFinger_01` -- so this can pick the wrong side, and only runs
    // when neither path form matched.
    for (var i = 0; i < bones.length; i += 1) {
      if (bones[i].name == name) return i;
    }
    if (!foldCase) return -1;
    if (path != null && path.isNotEmpty) {
      final folded =
          _foldedBonePathsOf(this)[normalizeBonePath(path).toLowerCase()];
      // An ambiguous key stops the search rather than falling through to the
      // name: if the path cannot say which bone was meant, the name -- which
      // is weaker -- certainly cannot.
      if (folded != null) return folded >= 0 ? folded : -1;
    }
    final byName = _foldedBoneNamesOf(this)[name.toLowerCase()];
    if (byName != null && byName >= 0) return byName;
    return -1;
  }

  /// The frame nearest a time in seconds, clamped to the clip.
  int frameAt(double seconds) {
    if (frameCount <= 1 || frameRate <= 0) return 0;
    final index = (seconds * frameRate).round();
    return index.clamp(0, frameCount - 1);
  }

  /// The axis-aligned bounds of every frame, so the view does not rescale as
  /// the clip plays.
  ({double minX, double maxX, double minY, double maxY}) get bounds {
    var minX = double.infinity;
    var maxX = -double.infinity;
    var minY = double.infinity;
    var maxY = -double.infinity;
    for (final frame in positions) {
      for (var i = 0; i + 11 < frame.length; i += 12) {
        minX = math.min(minX, frame[i + 9]);
        maxX = math.max(maxX, frame[i + 9]);
        minY = math.min(minY, frame[i + 10]);
        maxY = math.max(maxY, frame[i + 10]);
      }
    }
    if (!minX.isFinite) return (minX: 0, maxX: 1, minY: 0, maxY: 1);
    return (minX: minX, maxX: maxX, minY: minY, maxY: maxY);
  }
}

/// What an FBX turned out to contain. A file with a skeleton and curves but no
/// geometry is a legitimate asset, not an import failure.
enum FbxContentKind { mesh, animation }

/// Where a mesh was before the importer fitted it into the viewer's box.
///
/// The importer recentres and rescales every mesh so it can be framed, which
/// throws away both its position and its size. For a lone model that is
/// harmless. For a piece meant to sit on another model it is everything: a
/// helmet is authored at the origin of the joint it belongs to, at the
/// character's own scale, and neither fact survives the fit.
class MeshFraming {
  const MeshFraming({required this.center, required this.scale});

  final Vec3 center;
  final double scale;

  /// Reads the fields the importer emits, or null when they are absent.
  ///
  /// Absent means a file imported before the importer emitted them, so the
  /// caller has to cope rather than assume an identity: pretending the scale
  /// was 1 would put an attachment in the wrong place at the wrong size, which
  /// is worse than declining to place it.
  static MeshFraming? fromJson(Map<String, dynamic> json) {
    final center = json['framingCenter'] as List<dynamic>?;
    final scale = (json['framingScale'] as num?)?.toDouble();
    if (center == null || center.length < 3 || scale == null || scale <= 0) {
      return null;
    }
    return MeshFraming(
      center: Vec3(
        (center[0] as num).toDouble(),
        (center[1] as num).toDouble(),
        (center[2] as num).toDouble(),
      ),
      scale: scale,
    );
  }

  /// An emitted vertex put back where the artist built it.
  Vec3 toOriginal(Vec3 emitted) => Vec3(
    emitted.x / scale + center.x,
    emitted.y / scale + center.y,
    emitted.z / scale + center.z,
  );

  /// A point in the file's own coordinates, fitted into the viewer's box.
  Vec3 toEmitted(Vec3 original) => Vec3(
    (original.x - center.x) * scale,
    (original.y - center.y) * scale,
    (original.z - center.z) * scale,
  );
}

class MeshModel {
  MeshModel({
    required this.name,
    required this.vertices,
    required this.faces,
    this.materials = const [],
    this.textureFiles = const [],
    this.vertexColors = const [],
    this.kind = FbxContentKind.mesh,
    this.animationStacks = 0,
    this.skeleton,
    this.skin,
    this.framing,
    this.objectNames = const [],
    this.boneCount = 0,
    this.durationSeconds = 0,
    this.animationNames = const [],
  });

  /// The nodes the importer flattened into this mesh, by name.
  ///
  /// Usually one. A character sheet is a dozen: `Characters.fbx` in Dungeon
  /// Realms is `Chr_Hero_Female_01` through `Chr_Undead_Knight_01`, eleven
  /// bodies standing in one place, and the material split does not follow
  /// the node split -- Ancient Empire's sheet puts all eleven in a single
  /// material -- so the nodes are the only way to take such a file apart.
  final List<String> objectNames;

  /// True when the file carries animation or skeleton data and nothing to draw.
  bool get isAnimationOnly => kind == FbxContentKind.animation;

  factory MeshModel.normalized({
    required String name,
    required List<Vec3> vertices,
    required List<MeshFace> faces,
    List<Color> vertexColors = const [],
    List<MeshMaterial> materials = const [],
    List<String> textureFiles = const [],
  }) {
    var minX = double.infinity;
    var minY = double.infinity;
    var minZ = double.infinity;
    var maxX = -double.infinity;
    var maxY = -double.infinity;
    var maxZ = -double.infinity;
    for (final vertex in vertices) {
      minX = math.min(minX, vertex.x);
      minY = math.min(minY, vertex.y);
      minZ = math.min(minZ, vertex.z);
      maxX = math.max(maxX, vertex.x);
      maxY = math.max(maxY, vertex.y);
      maxZ = math.max(maxZ, vertex.z);
    }
    final center = Vec3(
      (minX + maxX) / 2,
      (minY + maxY) / 2,
      (minZ + maxZ) / 2,
    );
    final scale =
        2 /
        math.max(
          math.max(maxX - minX, maxY - minY),
          math.max(maxZ - minZ, .0001),
        );
    return MeshModel(
      name: name,
      vertices: vertices
          .map(
            (v) => Vec3(
              (v.x - center.x) * scale,
              (v.y - center.y) * scale,
              (v.z - center.z) * scale,
            ),
          )
          .toList(),
      faces: faces,
      vertexColors: vertexColors,
      materials: materials,
      textureFiles: textureFiles,
    );
  }

  /// The rig and its sampled motion, when the file carries one.
  final SkeletonAnimation? skeleton;

  /// How this mesh's vertices follow that rig, when it is skinned.
  final SkinBinding? skin;

  /// Where this mesh sat before it was fitted into the viewer's box.
  /// Null for a model imported before the importer emitted it.
  final MeshFraming? framing;

  /// This mesh with different vertex positions. Everything else is shared,
  /// so posing a character per frame does not rebuild its materials.
  MeshModel withVertices(List<Vec3> replacements) => MeshModel(
    name: name,
    vertices: replacements,
    faces: faces,
    materials: materials,
    textureFiles: textureFiles,
    vertexColors: vertexColors,
    kind: kind,
    animationStacks: animationStacks,
    skeleton: skeleton,
    skin: skin,
    framing: framing,
    objectNames: objectNames,
    boneCount: boneCount,
    durationSeconds: durationSeconds,
    animationNames: animationNames,
  );

  /// This mesh with its materials replaced. Geometry is untouched.
  MeshModel withMaterials(List<MeshMaterial> replacements) => MeshModel(
    name: name,
    vertices: vertices,
    faces: faces,
    materials: replacements,
    textureFiles: textureFiles,
    vertexColors: vertexColors,
    kind: kind,
    animationStacks: animationStacks,
    skeleton: skeleton,
    skin: skin,
    framing: framing,
    objectNames: objectNames,
    boneCount: boneCount,
    durationSeconds: durationSeconds,
    animationNames: animationNames,
  );

  final String name;
  final List<Vec3> vertices;
  final List<MeshFace> faces;
  final List<MeshMaterial> materials;
  final List<String> textureFiles;
  final FbxContentKind kind;
  final int animationStacks;
  final int boneCount;
  final double durationSeconds;
  final List<String> animationNames;
  final List<Color> vertexColors;

  List<String> get availableUvSets {
    final names = <String>{};
    for (final face in faces) {
      names.addAll(face.uvSets.keys.where((name) => name.trim().isNotEmpty));
    }
    return names.toList()..sort();
  }

  Color colorForMaterial(int materialIndex, {bool textured = false}) {
    if (materialIndex >= 0 && materialIndex < materials.length) {
      final material = materials[materialIndex];
      final base = textured && material.textureColor != null
          ? material.textureColor!
          : material.color;

      final baseRed = (base.r * 255).round().clamp(0, 255);
      final baseGreen = (base.g * 255).round().clamp(0, 255);
      final baseBlue = (base.b * 255).round().clamp(0, 255);
      final emissiveRed = (material.emissiveColor.r * 255).round().clamp(
        0,
        255,
      );
      final emissiveGreen = (material.emissiveColor.g * 255).round().clamp(
        0,
        255,
      );
      final emissiveBlue = (material.emissiveColor.b * 255).round().clamp(
        0,
        255,
      );

      var brightness = 0.88 + material.specularFactor.clamp(0.0, 1.0) * 0.22;
      brightness *= 1.0 - material.metalness.clamp(0.0, 1.0) * 0.08;
      brightness *= 0.82 + (1.0 - material.roughness.clamp(0.0, 1.0)) * 0.18;
      final emissiveWeight = material.emissiveFactor.clamp(0.0, 8.0) * 0.3;

      final red = (baseRed * brightness + emissiveRed * emissiveWeight)
          .round()
          .clamp(0, 255);
      final green = (baseGreen * brightness + emissiveGreen * emissiveWeight)
          .round()
          .clamp(0, 255);
      final blue = (baseBlue * brightness + emissiveBlue * emissiveWeight)
          .round()
          .clamp(0, 255);

      return Color.fromARGB(
        (base.a * 255).round().clamp(0, 255),
        red,
        green,
        blue,
      );
    }
    return const Color(0xff8fb8d8);
  }

  double opacityForMaterial(int materialIndex) {
    if (materialIndex >= 0 && materialIndex < materials.length) {
      final opacity = materials[materialIndex].opacity.clamp(0.0, 1.0);
      // Some FBX exports still encode transparency in a way that collapses
      // to near-zero; avoid disappearing meshes.
      if (opacity <= 0.03) return 1.0;
      return opacity;
    }
    return 1.0;
  }

  List<String> get allTexturePaths {
    final paths = <String>{...textureFiles};
    for (final material in materials) {
      paths.addAll(material.textures);
      paths.addAll(material.resolvedTextures);
    }
    return paths.where((path) => path.trim().isNotEmpty).toList();
  }

  Color? averageFaceVertexColor(MeshFace face) {
    if (vertexColors.length != vertices.length) return null;
    if (face.indices.isEmpty) return null;
    var red = 0;
    var green = 0;
    var blue = 0;
    var alpha = 0;
    var count = 0;
    for (final index in face.indices) {
      if (index < 0 || index >= vertexColors.length) continue;
      final color = vertexColors[index];
      // Alpha zero is what an exporter writes for a vertex nobody painted,
      // and it comes out as (0,0,0,0): black, if taken as a colour. The
      // character sheets carry it on a quarter of their vertices, which
      // turned whole bodies black while the rest of the set was fine -- so
      // the all-or-nothing rule on the set could not catch it. Unpainted
      // means untinted.
      if (color.a <= 0) continue;
      red += (color.r * 255).round().clamp(0, 255);
      green += (color.g * 255).round().clamp(0, 255);
      blue += (color.b * 255).round().clamp(0, 255);
      alpha += (color.a * 255).round().clamp(0, 255);
      count += 1;
    }
    if (count == 0) return null;
    return Color.fromARGB(
      (alpha / count).round(),
      (red / count).round(),
      (green / count).round(),
      (blue / count).round(),
    );
  }
}

class MeshMaterial {
  const MeshMaterial({
    required this.name,
    required this.color,
    required this.textures,
    this.resolvedTextures = const [],
    this.textureColor,
    this.textureImage,
    this.texturePixels,
    this.textureWidth = 0,
    this.textureHeight = 0,
    this.normalTexture = '',
    this.normalPixels,
    this.normalWidth = 0,
    this.normalHeight = 0,
    this.emissiveTexture = '',
    this.emissivePixels,
    this.emissiveWidth = 0,
    this.emissiveHeight = 0,
    this.opacity = 1.0,
    this.roughness = 0.7,
    this.metalness = 0.0,
    this.specularFactor = 0.2,
    this.emissiveFactor = 0.0,
    this.emissiveColor = const Color(0xff000000),
    this.shaderType = -1,
    this.shadingModel = '',
    this.uvSet = '',
    this.hasEmbeddedTexture = false,
  });

  /// This material with a different base texture, everything else kept.
  ///
  /// Used when the user picks a texture by hand: a model whose materials name
  /// nothing (an OBJ with no `mtllib`) or name a file that is not in the
  /// library still has UVs, so a chosen atlas maps onto it correctly.
  /// The base texture this material is drawing, by file name, or empty.
  String get textureName {
    final path = resolvedTextures.isNotEmpty
        ? resolvedTextures.first
        : (textures.isNotEmpty ? textures.first : '');
    if (path.isEmpty) return '';
    final cut = path.lastIndexOf(RegExp(r'[\\/]'));
    return cut < 0 ? path : path.substring(cut + 1);
  }

  /// The same material with no base texture: flat colour, as it loaded.
  ///
  /// What "None" in the picker means. An inferred texture is applied during
  /// the load, so turning it off cannot be done by simply not applying one.
  MeshMaterial withoutBaseTexture() {
    return MeshMaterial(
      name: name,
      color: color,
      textures: textures,
      resolvedTextures: const [],
      textureColor: textureColor,
      textureImage: null,
      texturePixels: null,
      textureWidth: 0,
      textureHeight: 0,
      normalTexture: normalTexture,
      normalPixels: normalPixels,
      normalWidth: normalWidth,
      normalHeight: normalHeight,
      emissiveTexture: emissiveTexture,
      emissivePixels: emissivePixels,
      emissiveWidth: emissiveWidth,
      emissiveHeight: emissiveHeight,
      opacity: opacity,
      roughness: roughness,
      metalness: metalness,
      specularFactor: specularFactor,
      emissiveFactor: emissiveFactor,
      emissiveColor: emissiveColor,
      shaderType: shaderType,
      shadingModel: shadingModel,
      uvSet: uvSet,
      hasEmbeddedTexture: false,
    );
  }

  MeshMaterial withBaseTexture({
    required String path,
    required ui.Image image,
    required Uint8List? pixels,
  }) {
    return MeshMaterial(
      name: name,
      color: color,
      textures: textures,
      resolvedTextures: [path],
      textureColor: textureColor,
      textureImage: image,
      texturePixels: pixels,
      textureWidth: image.width,
      textureHeight: image.height,
      normalTexture: normalTexture,
      normalPixels: normalPixels,
      normalWidth: normalWidth,
      normalHeight: normalHeight,
      emissiveTexture: emissiveTexture,
      emissivePixels: emissivePixels,
      emissiveWidth: emissiveWidth,
      emissiveHeight: emissiveHeight,
      opacity: opacity,
      roughness: roughness,
      metalness: metalness,
      specularFactor: specularFactor,
      emissiveFactor: emissiveFactor,
      emissiveColor: emissiveColor,
      shaderType: shaderType,
      shadingModel: shadingModel,
      uvSet: uvSet,
      hasEmbeddedTexture: hasEmbeddedTexture,
    );
  }

  final String name;
  final Color color;
  final List<String> textures;
  final List<String> resolvedTextures;
  final Color? textureColor;
  final ui.Image? textureImage;

  /// Raw RGBA of [textureImage], kept so a single texel can be read without
  /// going through the GPU. Synty-style models map a whole face to one texel,
  /// and those faces are drawn as a flat fill rather than a texture draw.
  final Uint8List? texturePixels;
  final int textureWidth;
  final int textureHeight;

  /// The normal map this material asked for, and its pixels once resolved.
  final String normalTexture;
  final Uint8List? normalPixels;
  final int normalWidth;
  final int normalHeight;

  bool get hasNormalMap => normalPixels != null && normalWidth > 0;

  /// Emissive map: light the material gives off, added after shading.
  final String emissiveTexture;
  final Uint8List? emissivePixels;
  final int emissiveWidth;
  final int emissiveHeight;

  bool get hasEmissiveMap => emissivePixels != null && emissiveWidth > 0;

  /// True when the material named textures and none of them could be found.
  /// Such a model renders as flat base colour, which reads as broken rather
  /// than as "the textures are elsewhere".
  bool get texturesMissing => textures.isNotEmpty && resolvedTextures.isEmpty;

  /// Emissive texel at (u, v) packed 0xRRGGBB, or null.
  int? sampleEmissiveRgb(double u, double v) {
    final pixels = emissivePixels;
    if (pixels == null || emissiveWidth <= 0 || emissiveHeight <= 0) {
      return null;
    }
    var fu = u - u.floorToDouble();
    var fv = v - v.floorToDouble();
    if (fu < 0) fu += 1;
    if (fv < 0) fv += 1;
    final x = (fu * (emissiveWidth - 1)).toInt();
    final y = (fv * (emissiveHeight - 1)).toInt();
    final index = (y * emissiveWidth + x) * 4;
    if (index + 2 >= pixels.length) return null;
    return (pixels[index] << 16) | (pixels[index + 1] << 8) | pixels[index + 2];
  }

  /// Tangent-space normal at [uv], decoded from the usual RGB encoding where
  /// (0.5, 0.5, 1.0) means "straight out of the surface".
  Vec3? sampleNormal(Vec2 uv) {
    final pixels = normalPixels;
    if (pixels == null || normalWidth <= 0 || normalHeight <= 0) return null;
    double wrap(double value) {
      final fraction = value - value.floorToDouble();
      return fraction < 0 ? fraction + 1 : fraction;
    }

    final x = (wrap(uv.x) * (normalWidth - 1)).round().clamp(
      0,
      normalWidth - 1,
    );
    final y = (wrap(uv.y) * (normalHeight - 1)).round().clamp(
      0,
      normalHeight - 1,
    );
    final index = (y * normalWidth + x) * 4;
    if (index + 2 >= pixels.length) return null;
    return Vec3(
      pixels[index] / 127.5 - 1.0,
      pixels[index + 1] / 127.5 - 1.0,
      pixels[index + 2] / 127.5 - 1.0,
    );
  }

  /// Texel at (u, v) packed as 0xRRGGBB, or null when there is nothing to
  /// sample. Used by the rasteriser's inner loop, where allocating a [Color]
  /// per pixel would cost more than the shading.
  int? sampleTextureRgb(double u, double v) {
    final pixels = texturePixels;
    if (pixels == null || textureWidth <= 0 || textureHeight <= 0) return null;
    var fu = u - u.floorToDouble();
    var fv = v - v.floorToDouble();
    if (fu < 0) fu += 1;
    if (fv < 0) fv += 1;
    var x = (fu * (textureWidth - 1)).round();
    var y = (fv * (textureHeight - 1)).round();
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    if (x > textureWidth - 1) x = textureWidth - 1;
    if (y > textureHeight - 1) y = textureHeight - 1;
    final index = (y * textureWidth + x) * 4;
    if (index + 2 >= pixels.length) return null;
    return (pixels[index] << 16) | (pixels[index + 1] << 8) | pixels[index + 2];
  }

  /// The colour at [uv], or null when there is nothing to sample.
  Color? sampleTexture(Vec2 uv) {
    final pixels = texturePixels;
    if (pixels == null || textureWidth <= 0 || textureHeight <= 0) return null;
    // UVs outside 0..1 wrap, which is what a tiling material expects.
    double wrap(double value) {
      final fraction = value - value.floorToDouble();
      return fraction < 0 ? fraction + 1 : fraction;
    }

    final x = (wrap(uv.x) * (textureWidth - 1)).round().clamp(
      0,
      textureWidth - 1,
    );
    final y = (wrap(uv.y) * (textureHeight - 1)).round().clamp(
      0,
      textureHeight - 1,
    );
    final index = (y * textureWidth + x) * 4;
    if (index + 3 >= pixels.length) return null;
    return Color.fromARGB(
      pixels[index + 3],
      pixels[index],
      pixels[index + 1],
      pixels[index + 2],
    );
  }

  final double opacity;
  final double roughness;
  final double metalness;
  final double specularFactor;
  final double emissiveFactor;
  final Color emissiveColor;
  final int shaderType;
  final String shadingModel;
  final String uvSet;
  final bool hasEmbeddedTexture;
}

class MeshFace {
  const MeshFace(
    this.indices, [
    this.materialIndex = 0,
    this.uvs = const [],
    this.uvSets = const {},
    this.objectIndex = 0,
  ]);
  final List<int> indices;
  final int materialIndex;

  /// Which node of the file this face came from; see [MeshModel.objectNames].
  final int objectIndex;
  final List<Vec2> uvs;
  final Map<String, List<Vec2>> uvSets;

  List<Vec2> uvsFor(String? requestedSet) {
    final name = requestedSet?.trim() ?? '';
    if (name.isNotEmpty) {
      final selected = uvSets[name];
      if (selected != null && selected.length == 3) return selected;
    }
    if (uvs.length == 3) return uvs;
    for (final candidate in uvSets.values) {
      if (candidate.length == 3) return candidate;
    }
    return const [];
  }
}

class Vec2 {
  const Vec2(this.x, this.y);
  final double x;
  final double y;
}

class Vec3 {
  const Vec3(this.x, this.y, this.z);
  final double x;
  final double y;
  final double z;
}

class AssetItem {
  AssetItem({
    required this.id,
    required this.name,
    required this.path,
    required this.relativePath,
    required this.sourceRoot,
    required this.sourceName,
    required this.ext,
    required this.type,
    required this.size,
    required this.modified,
    required this.tags,
    this.ignored = false,
    this.modelKind,
    this.rigFamily,
    this.rigSignature,
    this.referencedByModel = false,
  });

  final String id;
  final String name;
  final String path;
  final String relativePath;
  final String sourceRoot;
  final String sourceName;
  final String ext;
  final String type;
  final int size;
  final DateTime modified;
  final List<String> tags;
  bool ignored;

  /// For model assets: what the file actually turned out to contain, once
  /// something has looked. Null means not classified yet -- classifying an FBX
  /// costs an importer run, so it happens lazily and is persisted.
  String? modelKind;

  /// Which skeleton this file is built on, as a [RigFamily] name.
  ///
  /// Learned from the same probe that fills [modelKind] and persisted with it.
  /// Null means not yet classified; `none` means classified and rigless.
  String? rigFamily;

  /// Which rig this file is on, as [rigSignatureOf] of its bone names.
  ///
  /// The family is a label with four possible values; this is the identity.
  /// Two files with the same signature hold the same bone names, which is
  /// what decides whether a clip can drive a character -- the names
  /// themselves live once per signature in the catalog's `rig_bones` table
  /// rather than once per file. Null for a file with no bones, and for one
  /// probed before signatures existed.
  String? rigSignature;

  /// Set once some model has been read and found to use this image. Persisted,
  /// because it is only learned by importing a model.
  bool referencedByModel;

  /// Where this file sits in the list the view was derived from, stamped
  /// by [AssetListView.derive].
  ///
  /// The incremental path needs a changed asset's position without searching
  /// 480,826 rows for it, and a map from id to position costs tens of
  /// megabytes to hold. This is one int, and it is only ever trusted after
  /// the view has checked that the slot still holds this asset.
  int sortSlot = -1;

  /// Which model this file is a copy of: [twinKeyFor], computed once.
  ///
  /// Held per asset because collapsing versions asks it of every row in the
  /// list, twice per rebuild, and nothing it reads -- the path, the name, the
  /// type -- changes while Atlas is open.
  String get twinKey => _twinKey ??= twinKeyFor(this);
  String? _twinKey;

  /// This asset's folder path, lower-cased, computed once.
  ///
  /// Every sort in the app ties on it, and sorting the catalog is 9.1 million
  /// comparisons: building the string inside the comparator allocated some 18
  /// million of them. Held per asset rather than per sort so that changing
  /// the sort mode does not pay for it again.
  String get sortPathKey => _sortPathKey ??= relativePath.toLowerCase();
  String? _sortPathKey;

  /// The type to show and filter by. An FBX holding only a skeleton and curves
  /// is an animation, not a model, but only a parse can tell you that.
  String get effectiveType {
    if (modelKind == 'animation') return 'animation';
    // Only where the probe has not spoken: modelKind == 'mesh' is a real
    // answer and outranks any folder name.
    if (modelKind == null &&
        type == 'model' &&
        looksLikeAnimation(relativePath)) {
      return 'animation';
    }
    if (type == 'image' &&
        (referencedByModel || looksLikeTextureLocation(relativePath))) {
      return 'texture';
    }
    return type;
  }

  String? _searchName;
  String? _searchPath;
  String? _searchTags;
  String? _searchText;

  /// The three fields a query can name, folded to lowercase once on first
  /// use. Search used to lowercase all three for every asset on every
  /// keystroke.
  String get searchName => _searchName ??= name.toLowerCase();
  String get searchPath => _searchPath ??= relativePath.toLowerCase();
  String get searchTags => _searchTags ??= tags.join(' ').toLowerCase();

  /// All three at once, for a plain word. The NUL separators are what stop a
  /// term straddling two fields and matching something that is in neither.
  String get searchText =>
      _searchText ??= '$searchName\u0000$searchPath\u0000$searchTags';

  /// The text a query sees for one field. Mirrors row_search_values in
  /// atlas_mcp.py, field for field.
  String queryValue(String field) => switch (field) {
    'name' => searchName,
    'path' => searchPath,
    'tag' => searchTags,
    'type' => effectiveType,
    'ext' => ext.toLowerCase(),
    'rig' => rigFamily ?? '',
    _ => searchText,
  };
}

class ScanResult {
  const ScanResult({
    required this.assets,
    required this.skippedUnsupported,
    required this.skippedBinaryObj,
  });

  final List<AssetItem> assets;
  final int skippedUnsupported;
  final int skippedBinaryObj;
}

class ScanStatus {
  const ScanStatus(this.label, this.detail);

  final String label;
  final String detail;
}

class PersistedCatalog {
  const PersistedCatalog({
    required this.assets,
    required this.sourceRoots,
    this.rigBones = const {},
  });

  final List<AssetItem> assets;
  final Set<String> sourceRoots;

  /// The bone names behind each rig signature the assets refer to.
  final Map<String, List<String>> rigBones;
}

class AssetAtlasDatabase {
  AssetAtlasDatabase._();

  static final instance = AssetAtlasDatabase._();
  Database? _db;

  /// Schema history:
  ///   v1 - initial catalog, sources, projects, membership
  ///   v2 - indexes on the columns the app filters and joins by
  ///   v3 - asset ids rebuilt from source root + relative path, so editing a
  ///        file no longer orphans it from projects and ignore flags
  ///   v4 - model_kind, cached FBX classification (mesh vs animation-only)
  ///   v5 - referenced_by_model, images a model was found to use
  ///   v6 - settings
  ///   v7 - rig_family, the skeleton an FBX is built on
  ///   v8 - rig_signature per asset, and rig_bones: the bone names behind
  ///        each signature, stored once per rig rather than once per file
  static const schemaVersion = 8;

  /// Created identically by the v8 upgrade and by a fresh install.
  static const _rigBonesTable = '''
    CREATE TABLE IF NOT EXISTS rig_bones (
      signature TEXT PRIMARY KEY,
      bone_count INTEGER NOT NULL,
      bones_json TEXT NOT NULL
    )
  ''';

  /// Indexes are created identically by [_createSchema] and by the v2 upgrade
  /// so a fresh install and an upgraded install converge; see
  /// test/database_test.dart, which asserts they match.
  static const _indexStatements = [
    'CREATE INDEX IF NOT EXISTS idx_catalog_assets_source_root '
        'ON catalog_assets(source_root)',
    'CREATE INDEX IF NOT EXISTS idx_catalog_assets_type '
        'ON catalog_assets(type)',
    'CREATE INDEX IF NOT EXISTS idx_project_assets_project '
        'ON project_assets(project_id)',
  ];

  /// Where the catalog ended up, once [initialize] has run.
  ///
  /// Kept because other things belong beside it -- atlas_bridge.json, and
  /// the embedding store the tagging queue writes. Re-deriving the support
  /// directory would be right in production and wrong under the test seam
  /// below, which is exactly the kind of divergence that is invisible until
  /// a test writes into the real one.
  String? catalogPath;

  String? get catalogDirectory {
    final resolved = catalogPath;
    return resolved == null ? null : File(resolved).parent.path;
  }

  /// [databasePath] is a test seam; production passes nothing and the database
  /// lives in the app support directory.
  Future<void> initialize({String? databasePath}) async {
    if (_db != null) return;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final String dbPath;
    if (databasePath != null) {
      dbPath = databasePath;
    } else {
      final supportDir = await getApplicationSupportDirectory();
      dbPath =
          '${supportDir.path}${Platform.pathSeparator}asset_atlas_native.db';
    }
    catalogPath = dbPath;
    _db = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) {
            for (final statement in _indexStatements) {
              await db.execute(statement);
            }
          }
          if (oldVersion < 3) {
            await _migrateAssetIdsToV3(db);
          }
          if (oldVersion < 4) {
            await db.execute(
              'ALTER TABLE catalog_assets ADD COLUMN model_kind TEXT',
            );
          }
          if (oldVersion < 5) {
            await db.execute(
              'ALTER TABLE catalog_assets '
              'ADD COLUMN referenced_by_model INTEGER NOT NULL DEFAULT 0',
            );
          }
          if (oldVersion < 7) {
            await db.execute(
              'ALTER TABLE catalog_assets ADD COLUMN rig_family TEXT',
            );
          }
          if (oldVersion < 6) {
            await db.execute('''
            CREATE TABLE settings (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            )
            ''');
          }
          if (oldVersion < 8) {
            await db.execute(
              'ALTER TABLE catalog_assets ADD COLUMN rig_signature TEXT',
            );
            await db.execute(_rigBonesTable);
          }
        },
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE catalog_assets (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              path TEXT NOT NULL,
              relative_path TEXT NOT NULL,
              source_root TEXT NOT NULL,
              source_name TEXT NOT NULL,
              ext TEXT NOT NULL,
              type TEXT NOT NULL,
              size INTEGER NOT NULL,
              modified_ms INTEGER NOT NULL,
              tags_json TEXT NOT NULL,
              ignored INTEGER NOT NULL DEFAULT 0,
              model_kind TEXT,
              rig_family TEXT,
              rig_signature TEXT,
              referenced_by_model INTEGER NOT NULL DEFAULT 0
            )
          ''');
          await db.execute(_rigBonesTable);
          await db.execute('''
            CREATE TABLE catalog_sources (
              root_path TEXT PRIMARY KEY
            )
          ''');
          await db.execute('''
            CREATE TABLE projects (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              root_path TEXT,
              created_ms INTEGER NOT NULL
            )
          ''');
          await db.execute('''
            CREATE TABLE project_assets (
              project_id TEXT NOT NULL,
              asset_id TEXT NOT NULL,
              PRIMARY KEY (project_id, asset_id)
            )
          ''');
          await db.execute('''
            CREATE TABLE settings (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            )
          ''');
          for (final statement in _indexStatements) {
            await db.execute(statement);
          }
        },
      ),
    );
  }

  /// Reads one setting, or null when it was never written.
  Future<String?> readSetting(String key) async {
    await initialize();
    final rows = await _db!.query(
      'settings',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  /// Writes one setting. A null value clears it.
  Future<void> writeSetting(String key, String? value) async {
    await initialize();
    if (value == null) {
      await _db!.delete('settings', where: 'key = ?', whereArgs: [key]);
      return;
    }
    await _db!.insert('settings', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<PersistedCatalog> loadCatalog() async {
    await initialize();
    final db = _db!;
    final rows = await db.query('catalog_assets');
    final sourceRows = await db.query('catalog_sources');
    final assets = rows.map((row) {
      return AssetItem(
        id: row['id'] as String,
        name: row['name'] as String,
        path: row['path'] as String,
        relativePath: row['relative_path'] as String,
        sourceRoot: row['source_root'] as String,
        sourceName: row['source_name'] as String,
        ext: row['ext'] as String,
        type: row['type'] as String,
        size: row['size'] as int,
        modified: DateTime.fromMillisecondsSinceEpoch(
          row['modified_ms'] as int,
        ),
        tags: ((jsonDecode(row['tags_json'] as String) as List<dynamic>)
            .cast<String>()),
        ignored: (row['ignored'] as int) == 1,
        modelKind: row['model_kind'] as String?,
        rigFamily: row['rig_family'] as String?,
        rigSignature: row['rig_signature'] as String?,
        referencedByModel: (row['referenced_by_model'] as int? ?? 0) == 1,
      );
    }).toList();
    final sourceRoots = sourceRows
        .map((row) => row['root_path'] as String)
        .toSet();

    // Catalogs scanned before AppleDouble filtering existed still hold these
    // sidecars, and one of them crashed the audio plugin. Drop them here too
    // rather than waiting for a full re-scan.
    final stale = assets
        .where(
          (asset) =>
              isAppleDoubleName(asset.name) ||
              asset.relativePath.toLowerCase().contains('__macosx/'),
        )
        .toList();
    if (stale.isNotEmpty) {
      assets.removeWhere(stale.contains);
      unawaited(
        deleteAssetsByIds([for (final asset in stale) asset.id]).catchError((
          Object error,
        ) {
          fbxLog('Could not drop AppleDouble rows: $error');
        }),
      );
      fbxLog('Dropped ${stale.length} AppleDouble entries from the catalog.');
    }

    return PersistedCatalog(
      assets: assets,
      sourceRoots: sourceRoots,
      rigBones: await loadRigBones(),
    );
  }

  /// Rebuilds every asset id in the content-independent v2 format and
  /// remaps project membership onto the new ids.
  ///
  /// Runs inside sqflite's upgrade transaction, so catalog_assets and
  /// project_assets cannot end up disagreeing: either both are rewritten or
  /// neither is. Membership rows whose asset is already gone are dropped and
  /// counted rather than left dangling.
  static Future<void> _migrateAssetIdsToV3(Database db) async {
    final rows = await db.query(
      'catalog_assets',
      columns: ['id', 'source_root', 'source_name', 'relative_path'],
    );

    final newIdByOldId = <String, String>{};
    final claimedNewIds = <String>{};
    var droppedDuplicates = 0;

    for (final row in rows) {
      final oldId = row['id'] as String;
      final newId = buildAssetId(
        sourceRoot: row['source_root'] as String,
        relativePath: assetIdRelativePathFromStored(
          relativePath: row['relative_path'] as String,
          sourceName: row['source_name'] as String,
        ),
      );
      if (!claimedNewIds.add(newId)) {
        // Two rows describing the same place: keep the first, drop the rest.
        await db.delete('catalog_assets', where: 'id = ?', whereArgs: [oldId]);
        droppedDuplicates += 1;
        continue;
      }
      newIdByOldId[oldId] = newId;
    }

    // Batched: a real catalog is tens of thousands of rows, and one statement
    // per row turned this into a visible freeze on first launch.
    final updates = db.batch();
    for (final entry in newIdByOldId.entries) {
      if (entry.key == entry.value) continue;
      updates.rawUpdate('UPDATE catalog_assets SET id = ? WHERE id = ?', [
        entry.value,
        entry.key,
      ]);
    }
    await updates.commit(noResult: true);

    final membership = await db.query('project_assets');
    await db.delete('project_assets');
    var droppedMembership = 0;
    final inserts = db.batch();
    for (final row in membership) {
      final mapped = newIdByOldId[row['asset_id'] as String];
      if (mapped == null) {
        droppedMembership += 1;
        continue;
      }
      inserts.insert('project_assets', {
        'project_id': row['project_id'],
        'asset_id': mapped,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await inserts.commit(noResult: true);

    fbxLog(
      'Migrated ${newIdByOldId.length} asset ids to v3 '
      '(dropped $droppedDuplicates duplicate assets, '
      '$droppedMembership orphaned membership rows).',
    );
  }

  /// Releases the handle so a later [initialize] can open a different file.
  /// Used by tests, which each need their own database.
  Future<void> close() async {
    final db = _db;
    _db = null;
    await db?.close();
  }

  Map<String, Object?> _rowFor(AssetItem asset) => {
    'id': asset.id,
    'name': asset.name,
    'path': asset.path,
    'relative_path': asset.relativePath,
    'source_root': asset.sourceRoot,
    'source_name': asset.sourceName,
    'ext': asset.ext,
    'type': asset.type,
    'size': asset.size,
    'modified_ms': asset.modified.millisecondsSinceEpoch,
    'tags_json': jsonEncode(asset.tags),
    'ignored': asset.ignored ? 1 : 0,
    'model_kind': asset.modelKind,
    // Was missing, and saveCatalog deletes every row before reinserting --
    // so each save wrote NULL over the whole column. The read at
    // _assetFromRow and the per-row write at the lazy classifier both
    // handled it, which is why it looked like it worked: a rig read for one
    // filter survived until the next scan and then vanished, taking
    // backfill_rigs.py's 34,801 answers with it. That is the "a rescan
    // empties rig_family" everyone had learned to expect.
    'rig_family': asset.rigFamily,
    // Saved for the same reason rig_family is: saveCatalog replaces every
    // row, so a column it forgets is a column the next scan empties.
    'rig_signature': asset.rigSignature,
    'referenced_by_model': asset.referencedByModel ? 1 : 0,
  };

  /// Full replace. Only correct after a scan, where the catalog really did
  /// change wholesale - never for a single-field edit.
  Future<void> saveCatalog({
    required List<AssetItem> assets,
    required List<String> sourceRoots,
  }) async {
    await initialize();
    final db = _db!;
    await db.transaction((txn) async {
      await txn.delete('catalog_assets');
      await txn.delete('catalog_sources');
      final batch = txn.batch();
      for (final rootPath in sourceRoots) {
        batch.insert('catalog_sources', {'root_path': rootPath});
      }
      for (final asset in assets) {
        batch.insert(
          'catalog_assets',
          _rowFor(asset),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      // noResult: collecting per-row results for a 100k-row catalog allocates
      // a list nobody reads.
      await batch.commit(noResult: true);
    });
  }

  /// One row, one statement. Toggling an ignore flag used to delete and
  /// reinsert the entire catalog.
  Future<void> updateAssetIgnored({
    required String assetId,
    required bool ignored,
  }) async {
    await initialize();
    await _db!.update(
      'catalog_assets',
      {'ignored': ignored ? 1 : 0},
      where: 'id = ?',
      whereArgs: [assetId],
    );
  }

  Future<void> updateAssetModelKind({
    required String assetId,
    required String modelKind,
  }) async {
    await initialize();
    await _db!.update(
      'catalog_assets',
      {'model_kind': modelKind},
      where: 'id = ?',
      whereArgs: [assetId],
    );
  }

  /// Writes a chunk of classifications in one transaction. Doing this per
  /// asset meant tens of thousands of separate writes.
  /// Stores what the classification pass learned.
  ///
  /// Values are [FbxClassification.encode]d, carrying both the kind and the
  /// rig family, which are written to their own columns here.
  Future<void> updateAssetModelKinds(Map<String, String> kindByAssetId) async {
    if (kindByAssetId.isEmpty) return;
    await initialize();
    await _db!.transaction((txn) async {
      final batch = txn.batch();
      for (final entry in kindByAssetId.entries) {
        final decoded = FbxClassification.decode(entry.value);
        batch.update(
          'catalog_assets',
          {
            'model_kind': decoded.kind,
            'rig_family': decoded.rig,
            'rig_signature': decoded.signature,
          },
          where: 'id = ?',
          whereArgs: [entry.key],
        );
        // The names go in once per rig. `IGNORE` rather than `REPLACE`: a
        // signature is the hash of exactly these names, so a row that is
        // already there says the same thing, and rewriting it would be
        // thousands of pointless writes on a backfill.
        if (decoded.signature != null && decoded.bones.isNotEmpty) {
          batch.insert('rig_bones', {
            'signature': decoded.signature,
            'bone_count': decoded.bones.length,
            'bones_json': jsonEncode(decoded.bones),
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
      }
      await batch.commit(noResult: true);
    });
  }

  /// The bone names behind every signature the catalog knows.
  ///
  /// A few dozen rows: 224 clips sampled across this library hold 12 distinct
  /// rigs, 800 characters hold 42. Read once when the catalog opens.
  Future<Map<String, List<String>>> loadRigBones() async {
    await initialize();
    final rows = await _db!.query('rig_bones');
    return {
      for (final row in rows)
        row['signature'] as String:
            (jsonDecode(row['bones_json'] as String) as List<dynamic>)
                .cast<String>(),
    };
  }

  /// Records that a model uses these images, so they read as textures rather
  /// than as ordinary pictures.
  Future<void> markAssetsReferencedByModel(List<String> assetIds) async {
    if (assetIds.isEmpty) return;
    await initialize();
    await _db!.transaction((txn) async {
      final batch = txn.batch();
      for (final id in assetIds) {
        batch.update(
          'catalog_assets',
          {'referenced_by_model': 1},
          where: 'id = ?',
          whereArgs: [id],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> deleteAssetsByIds(List<String> assetIds) async {
    if (assetIds.isEmpty) return;
    await initialize();
    await _db!.transaction((txn) async {
      final batch = txn.batch();
      for (final id in assetIds) {
        batch.delete('catalog_assets', where: 'id = ?', whereArgs: [id]);
        batch.delete('project_assets', where: 'asset_id = ?', whereArgs: [id]);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> upsertAssets(List<AssetItem> assets) async {
    if (assets.isEmpty) return;
    await initialize();
    await _db!.transaction((txn) async {
      final batch = txn.batch();
      for (final asset in assets) {
        batch.insert(
          'catalog_assets',
          _rowFor(asset),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> deleteAssetsForSourceRoot(String rootPath) async {
    await initialize();
    await _db!.transaction((txn) async {
      await txn.delete(
        'catalog_assets',
        where: 'source_root = ?',
        whereArgs: [rootPath],
      );
      await txn.delete(
        'catalog_sources',
        where: 'root_path = ?',
        whereArgs: [rootPath],
      );
    });
  }

  Future<void> replaceSourceRoots(List<String> rootPaths) async {
    await initialize();
    await _db!.transaction((txn) async {
      await txn.delete('catalog_sources');
      final batch = txn.batch();
      for (final rootPath in rootPaths) {
        batch.insert('catalog_sources', {'root_path': rootPath});
      }
      await batch.commit(noResult: true);
    });
  }

  Future<String> saveProject({
    required String name,
    required String? rootPath,
    required int createdMs,
  }) async {
    await initialize();
    final db = _db!;
    final projectId = '${DateTime.now().millisecondsSinceEpoch}-$name';
    await db.insert('projects', {
      'id': projectId,
      'name': name,
      'root_path': rootPath,
      'created_ms': createdMs,
    });
    return projectId;
  }

  Future<PersistedProject?> findProjectByName(String name) async {
    await initialize();
    final db = _db!;
    final rows = await db.query(
      'projects',
      where: 'LOWER(name) = LOWER(?)',
      whereArgs: [name],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return PersistedProject(
      id: row['id'] as String,
      name: row['name'] as String,
      rootPath: row['root_path'] as String?,
      createdMs: row['created_ms'] as int,
    );
  }

  Future<List<PersistedProject>> listProjects() async {
    await initialize();
    final db = _db!;
    final rows = await db.query('projects', orderBy: 'created_ms DESC');
    return rows
        .map(
          (row) => PersistedProject(
            id: row['id'] as String,
            name: row['name'] as String,
            rootPath: row['root_path'] as String?,
            createdMs: row['created_ms'] as int,
          ),
        )
        .toList();
  }

  Future<Set<String>> loadProjectAssetIds(String projectId) async {
    await initialize();
    final db = _db!;
    final rows = await db.query(
      'project_assets',
      columns: ['asset_id'],
      where: 'project_id = ?',
      whereArgs: [projectId],
    );
    return rows.map((row) => row['asset_id'] as String).toSet();
  }

  Future<void> replaceProjectAssetIds({
    required String projectId,
    required List<String> assetIds,
  }) async {
    await initialize();
    final db = _db!;
    await db.transaction((txn) async {
      await txn.delete(
        'project_assets',
        where: 'project_id = ?',
        whereArgs: [projectId],
      );
      for (final assetId in assetIds.toSet()) {
        await txn.insert('project_assets', {
          'project_id': projectId,
          'asset_id': assetId,
        });
      }
    });
  }

  Future<void> updateProject({
    required String projectId,
    required String name,
    required String? rootPath,
  }) async {
    await initialize();
    final db = _db!;
    await db.update(
      'projects',
      {'name': name, 'root_path': rootPath},
      where: 'id = ?',
      whereArgs: [projectId],
    );
  }

  Future<void> deleteProject(String projectId) async {
    await initialize();
    final db = _db!;
    await db.transaction((txn) async {
      await txn.delete(
        'project_assets',
        where: 'project_id = ?',
        whereArgs: [projectId],
      );
      await txn.delete('projects', where: 'id = ?', whereArgs: [projectId]);
    });
  }
}

enum _ProjectDialogAction { load, rename, delete }

class _ProjectDialogResult {
  const _ProjectDialogResult({required this.action, required this.project});

  final _ProjectDialogAction action;
  final PersistedProject project;
}

class PersistedProject {
  const PersistedProject({
    required this.id,
    required this.name,
    required this.rootPath,
    required this.createdMs,
  });

  final String id;
  final String name;
  final String? rootPath;
  final int createdMs;
}













// ---------------------------------------------------------------------------
// The MCP bridge
// ---------------------------------------------------------------------------

/// A loopback HTTP server that answers questions only the running app can.
///
/// The MCP server reads the catalog directly and answers most questions from
/// it, but three of them are not in the database: whether a model's textures
/// actually resolve, whether a file is one model or a sheet of twelve, and
/// whether a clip will drive a given character. Atlas computes all of that,
/// here, in this file -- the texture scoring, [objectSlotsOf], the rig
/// comparison -- and restating any of it in Python would be two copies of
/// load-bearing logic drifting apart, which is what the `attachPoints` guard
/// test in `test_atlas_mcp.py` exists to catch.
///
/// So the MCP asks the app instead. The cost is that those tools need Atlas
/// open; the catalog tools go on working without it.
///
/// Loopback only, and a token the caller has to echo back: any process on this
/// machine can reach a listening socket, and this one loads and rasterises
/// files on request.
class AtlasBridge {
  AtlasBridge._();

  static final instance = AtlasBridge._();

  HttpServer? _server;
  String _token = '';
  File? _descriptor;
  List<AssetItem> Function()? _catalog;

  bool get running => _server != null;
  int? get port => _server?.port;

  /// Where the app's live asset list comes from.
  ///
  /// A supplier rather than a copy: the list changes as scans finish, and a
  /// stale snapshot would answer texture and attachment questions against a
  /// library that no longer matches the one on screen.
  void bindCatalog(List<AssetItem> Function() supplier) {
    _catalog = supplier;
  }

  List<AssetItem> get _assets => _catalog?.call() ?? const [];

  Future<void> start({Directory? descriptorDirectory}) async {
    if (_server != null) return;
    final random = math.Random.secure();
    _token = List<int>.generate(24, (_) => random.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;

    final directory =
        descriptorDirectory ?? await getApplicationSupportDirectory();
    _descriptor = File(
      '${directory.path}${Platform.pathSeparator}$atlasBridgeFileName',
    );
    try {
      _descriptor!.writeAsStringSync(
        jsonEncode({
          'port': server.port,
          'token': _token,
          'version': appVersion,
          'pid': pid,
          'started': DateTime.now().toIso8601String(),
        }),
      );
    } catch (error) {
      // A bridge nobody can find is no reason to fail startup: the app's own
      // job is unaffected.
      fbxLog('Bridge descriptor could not be written: $error');
    }

    server.listen(
      _handle,
      onError: (Object error) => fbxLog('Bridge listen error: $error'),
      cancelOnError: false,
    );
    fbxLog('MCP bridge listening on 127.0.0.1:${server.port}');
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    final descriptor = _descriptor;
    _descriptor = null;
    if (descriptor != null) {
      try {
        if (descriptor.existsSync()) descriptor.deleteSync();
      } catch (_) {
        // Leaving a stale descriptor behind is survivable: the port will
        // refuse the connection and the client says Atlas is not running.
      }
    }
    await server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    try {
      if (request.headers.value(atlasBridgeTokenHeader) != _token) {
        response.statusCode = HttpStatus.forbidden;
        response.write(jsonEncode({'error': 'Bad or missing bridge token.'}));
        return;
      }

      final route = request.uri.path;
      if (route == '/health') {
        response.write(
          jsonEncode({
            'version': appVersion,
            'assets': _assets.length,
            'pid': pid,
          }),
        );
        return;
      }

      final body = await utf8.decoder.bind(request).join();
      final payload = body.trim().isEmpty
          ? const <String, Object?>{}
          : (jsonDecode(body) as Map<String, Object?>);

      final Map<String, Object?> answer;
      switch (route) {
        case '/inspect':
          answer = await bridgeInspect(payload, _assets);
        case '/rig_compat':
          answer = await bridgeRigCompat(payload, _assets);
        case '/render':
          answer = await bridgeRender(payload, _assets);
        default:
          response.statusCode = HttpStatus.notFound;
          response.write(jsonEncode({'error': 'No route $route.'}));
          return;
      }
      response.write(jsonEncode(answer));
    } on BridgeRequestException catch (error) {
      response.statusCode = HttpStatus.badRequest;
      response.write(jsonEncode({'error': error.message}));
    } catch (error) {
      response.statusCode = HttpStatus.internalServerError;
      response.write(jsonEncode({'error': '$error'}));
    } finally {
      try {
        await response.close();
      } catch (_) {
        // The client hung up; nothing left to say.
      }
    }
  }
}

/// The file Atlas drops its port and token into, beside the catalog database.
const atlasBridgeFileName = 'atlas_bridge.json';

/// The header the caller echoes its token back in.
const atlasBridgeTokenHeader = 'X-Atlas-Token';

/// Something the caller asked for that cannot be answered, as opposed to a
/// fault in answering it. Becomes a 400 and a sentence, not a stack trace.
class BridgeRequestException implements Exception {
  const BridgeRequestException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// JSON cannot carry an infinity or a NaN, and two of these measurements are
/// legitimately both: [rigAxisDifference] returns infinity for "no comparison
/// possible", and an empty mesh has no bounds. Null says that honestly.
Object? _jsonNumber(double value) => value.isFinite ? value : null;

/// Finds the one asset a request means.
///
/// Exact path first, then a path ending, then a unique name. A name that
/// matches several files is an error rather than a guess -- picking the first
/// of eleven `SM_Door_01.fbx` would answer confidently about the wrong file.
int? _catalogByIdIdentity;
Map<String, AssetItem>? _catalogByIdCache;

/// The catalog keyed on asset id.
///
/// [bridgeFindAsset] accepts an id as well as a path, and the path half is
/// already answered by [_catalogByNormalizedPath] -- which the render path
/// builds anyway, so during a tagging pass this is the only new map. Keeping
/// a second copy of the normalized paths here would have cost another 20 MB
/// and another half-second to build, to answer a question already answered.
///
/// No normalizing: an id is compared verbatim, because that is what the walk
/// this replaced did.
Map<String, AssetItem> _catalogById(List<AssetItem> assets) {
  final identity = identityHashCode(assets) ^ assets.length;
  final cached = _catalogByIdCache;
  if (cached != null && _catalogByIdIdentity == identity) return cached;
  final byId = <String, AssetItem>{};
  for (final asset in assets) {
    byId.putIfAbsent(asset.id, () => asset);
  }
  _catalogByIdIdentity = identity;
  _catalogByIdCache = byId;
  return byId;
}

AssetItem bridgeFindAsset(
  String? needle,
  List<AssetItem> assets, {
  bool byScan = false,
}) {
  final wanted = (needle ?? '').trim();
  if (wanted.isEmpty) {
    throw const BridgeRequestException('No path given.');
  }
  if (assets.isEmpty) {
    throw const BridgeRequestException(
      'Atlas has no catalog loaded yet. Wait for it to finish opening.',
    );
  }

  final key = normalizePathKey(wanted);
  if (byScan) {
    // The walk the index replaced, kept so the two can be compared: a test
    // holds them to the same answer and a benchmark to the same question.
    for (final asset in assets) {
      if (normalizePathKey(asset.path) == key) return asset;
      if (asset.id == wanted) return asset;
    }
  } else {
    // Two lookups because the loop asked two different questions: the path
    // compared normalized, the id verbatim.
    final byPath = _catalogByNormalizedPath(assets)[key];
    final byId = _catalogById(assets)[wanted];
    if (byPath != null && byId != null && !identical(byPath, byId)) {
      // A needle that is one asset's id and a *different* asset's path. The
      // walk returned whichever of them came first in the catalog, and two
      // maps cannot say which that is -- so this one case pays for a walk,
      // which is right for something that takes an id shaped like a path.
      for (final asset in assets) {
        if (identical(asset, byPath) || identical(asset, byId)) return asset;
      }
    }
    final either = byPath ?? byId;
    if (either != null) return either;
  }

  final suffixed = <AssetItem>[];
  final named = <AssetItem>[];
  final lowerName = wanted.toLowerCase();
  for (final asset in assets) {
    if (normalizePathKey(asset.path).endsWith(key)) suffixed.add(asset);
    if (asset.name.toLowerCase() == lowerName) named.add(asset);
  }
  for (final candidates in [suffixed, named]) {
    if (candidates.length == 1) return candidates.first;
    if (candidates.length > 1) {
      final sample = candidates
          .take(4)
          .map((a) => a.path)
          .join('\n  ');
      throw BridgeRequestException(
        '$wanted matches ${candidates.length} assets. Give a full path. '
        'For example:\n  $sample',
      );
    }
  }
  throw BridgeRequestException('Nothing in the catalog matches $wanted.');
}

/// What a material asks for and what it got.
Map<String, Object?> _materialReport(MeshMaterial material) {
  final textured = material.textureWidth > 0 && material.textureHeight > 0;
  final resolved = material.resolvedTextures
      .where((reference) => reference.trim().isNotEmpty)
      .toList();
  final missing = material.texturesMissing
      ? material.textures.where((t) => t.trim().isNotEmpty).toList()
      : const <String>[];
  return {
    'name': material.name,
    'summary': textured
        ? materialSummaryLine(
            material,
            width: material.textureWidth,
            height: material.textureHeight,
          )
        : materialSummaryLine(material),
    'textured': textured,
    'asks': material.textures,
    'resolved': resolved,
    'missing': missing,
    'normalMap': material.hasNormalMap,
    'emissiveMap': material.hasEmissiveMap,
    'uvSet': material.uvSet,
  };
}

/// The archive a zipped asset lives in, by name. Null for a loose file.
///
/// Not [assetContainerKey], which is normalised for comparison -- lowercased,
/// separators folded -- and so is the wrong thing to show anyone. This is the
/// name as it reads on disk, and for these packs the archive *is* the pack.
String? bridgeArchiveName(AssetItem asset) {
  final zip = parseZipVirtualPath(asset.path);
  if (zip == null) return null;
  return zip.zipPath.split(_pathSeparatorPattern).last;
}

/// Whether this file is one model, a sheet of several, or a kit of parts.
///
/// The three cases need different handling downstream and nothing in the file
/// name distinguishes them, which is why a model asking "can I use this" has
/// to be told which it is. See [materialsAreStackedVariants] and
/// [modelIsModularKit] for how each is decided.
String bridgeModelShape(MeshModel mesh) {
  if (mesh.isAnimationOnly) return 'animation';
  if (objectsAreStackedVariants(mesh) || materialsAreStackedVariants(mesh)) {
    return 'sheet';
  }
  if (modelIsModularKit(mesh)) return 'kit';
  return 'model';
}

/// Everything the app knows about one model, as JSON.
Future<Map<String, Object?>> bridgeInspect(
  Map<String, Object?> payload,
  List<AssetItem> assets,
) async {
  final asset = bridgeFindAsset(payload['path'] as String?, assets);
  if (asset.effectiveType != 'model' && asset.effectiveType != 'animation') {
    throw BridgeRequestException(
      '${asset.name} is a ${asset.effectiveType}, not a model. '
      'inspect_model reads geometry.',
    );
  }

  final mesh = await loadMesh(asset, allAssets: assets);
  final shape = bridgeModelShape(mesh);
  final framing = framingOf(mesh);

  var minX = double.infinity, minY = double.infinity, minZ = double.infinity;
  var maxX = -double.infinity, maxY = -double.infinity, maxZ = -double.infinity;
  for (final vertex in mesh.vertices) {
    minX = math.min(minX, vertex.x);
    minY = math.min(minY, vertex.y);
    minZ = math.min(minZ, vertex.z);
    maxX = math.max(maxX, vertex.x);
    maxY = math.max(maxY, vertex.y);
    maxZ = math.max(maxZ, vertex.z);
  }

  // The viewer fits every model into the same box, so the drawn size says
  // nothing about how big the thing is. The framing scale undoes that, and is
  // the only way to answer "what units is this in" -- which decides whether a
  // prop arrives in an Unreal level a hundred times too big.
  final authoredSize = framing == null || framing.scale <= 0
      ? null
      : [
          (maxX - minX) / framing.scale,
          (maxY - minY) / framing.scale,
          (maxZ - minZ) / framing.scale,
        ];

  final slots = objectSlotsOf(mesh);
  final warnings = <String>[];
  var missingTextures = 0;
  var resolvedTextures = 0;
  for (final material in mesh.materials) {
    if (material.texturesMissing) {
      missingTextures += 1;
    } else if (material.textureWidth > 0) {
      resolvedTextures += 1;
    }
  }
  if (missingTextures > 0) {
    warnings.add(
      '$missingTextures of ${mesh.materials.length} materials ask for a '
      'texture that is not in the library. They draw flat.',
    );
  }
  if (shape == 'sheet') {
    warnings.add(
      'This file is several whole models standing in the same place, not one '
      'model. Imported whole they interpenetrate. Take it apart by object.',
    );
  }
  if (shape == 'kit') {
    warnings.add(
      'This file is a kit: ${slots.length} slots of interchangeable parts, '
      'all stacked at their joints. Draw one variant per slot, not all.',
    );
  }
  if (authoredSize == null && asset.ext == 'obj') {
    warnings.add(
      'OBJ carries no units. These packs ship OBJ in centimetres beside an '
      'FBX in metres, so prefer the FBX twin if there is one.',
    );
  }
  if (authoredSize == null && asset.ext == 'stl') {
    warnings.add(
      'STL carries no units, no UVs and no materials -- only triangles. It '
      'is a 3D-printing format, and these kits ship an FBX or OBJ twin '
      'beside it; prefer that for anything that needs texturing.',
    );
  }

  final skeleton = mesh.skeleton;
  final rigFamily = skeleton == null
      ? rigFamilyByName(asset.rigFamily)
      : rigFamilyOfSkeleton(skeleton);

  return {
    'name': asset.name,
    'path': asset.path,
    'container': assetContainerKey(asset),
    'archive': bridgeArchiveName(asset),
    'pack': asset.sourceName,
    'ext': asset.ext,
    'size': asset.size,
    'shape': shape,
    'kind': mesh.isAnimationOnly ? 'animation' : 'mesh',
    'vertices': mesh.vertices.length,
    'faces': mesh.faces.length,
    'objects': mesh.objectNames.length,
    'objectNames': mesh.objectNames.take(40).toList(),
    'bounds': mesh.vertices.isEmpty
        ? null
        : {
            'min': [
              _jsonNumber(minX),
              _jsonNumber(minY),
              _jsonNumber(minZ),
            ],
            'max': [
              _jsonNumber(maxX),
              _jsonNumber(maxY),
              _jsonNumber(maxZ),
            ],
          },
    'authoredSize': authoredSize?.map(_jsonNumber).toList(),
    'framingScale': framing == null ? null : _jsonNumber(framing.scale),
    'materials': [for (final m in mesh.materials) _materialReport(m)],
    'texturesResolved': resolvedTextures,
    'texturesMissing': missingTextures,
    'rig': {
      'family': rigFamily.name,
      'label': rigFamily.label,
      'bones': skeleton?.bones.length ?? mesh.boneCount,
      'skinned': mesh.skin != null,
      'frames': skeleton?.frameCount ?? 0,
      'durationSeconds': _jsonNumber(mesh.durationSeconds),
      'clips': mesh.animationNames,
    },
    'slots': [
      for (final slot in slots)
        {
          'key': slot.key,
          'label': slotDisplayName(slot.key),
          'variants': slot.objects.length,
        },
    ],
    'attachments': [
      for (final candidate in findAttachmentCandidates(
        character: asset,
        allAssets: assets,
      ).take(60))
        {
          'name': candidate.name,
          'path': candidate.path,
          'point': attachPointFor(candidate.name)?.name,
        },
    ],
    'textureVariants': [
      for (final variant in findTextureVariants(
        mesh: mesh,
        model: asset,
        allAssets: assets,
      ))
        {'name': variant.name, 'path': variant.path},
    ],
    'warnings': warnings,
  };
}

/// Whether a clip will drive a character, and how well.
Future<Map<String, Object?>> bridgeRigCompat(
  Map<String, Object?> payload,
  List<AssetItem> assets,
) async {
  final character = bridgeFindAsset(payload['character'] as String?, assets);
  final clip = bridgeFindAsset(payload['clip'] as String?, assets);

  final characterMesh = await loadMesh(character, allAssets: assets);
  final clipMesh = await loadMesh(clip, allAssets: assets);

  final characterRig = characterMesh.skeleton;
  final clipRig = clipMesh.skeleton;
  if (characterRig == null) {
    throw BridgeRequestException(
      '${character.name} has no skeleton, so nothing can animate it.',
    );
  }
  if (clipRig == null) {
    throw BridgeRequestException(
      '${clip.name} carries no skeleton or motion, so it is not a clip.',
    );
  }

  final characterFamily = rigFamilyOfSkeleton(characterRig);
  final clipFamily = rigFamilyOfSkeleton(clipRig);
  final shared = rigBoneOverlap(characterRig, clipRig);
  final compatible = rigFamiliesCompatible(characterFamily, clipFamily);
  final difference = rigAxisDifference(characterRig, clipRig);

  final String verdict;
  if (!compatible) {
    verdict =
        'No. ${characterFamily.label} and ${clipFamily.label} are different '
        'rigs; they share $shared bones.';
  } else if (!rigMatch(characterRig, clipRig)) {
    verdict =
        'No. Only $shared of ${characterRig.bones.length} bones in common, '
        'too few to drive this character.';
  } else if (!difference.isFinite) {
    verdict = 'Probably not: the rigs cannot be compared in their rest poses.';
  } else if (difference < 5) {
    verdict =
        'Yes. $shared shared bones and rest poses agree to '
        '${difference.toStringAsFixed(1)} degrees.';
  } else {
    verdict =
        'Playable, but the rest poses differ by '
        '${difference.toStringAsFixed(1)} degrees over $shared shared bones, '
        'so expect the limbs to sit wrong unless Atlas retargets it.';
  }

  return {
    'character': {
      'name': character.name,
      'path': character.path,
      'family': characterFamily.name,
      'label': characterFamily.label,
      'bones': characterRig.bones.length,
    },
    'clip': {
      'name': clip.name,
      'path': clip.path,
      'family': clipFamily.name,
      'label': clipFamily.label,
      'bones': clipRig.bones.length,
      'frames': clipRig.frameCount,
      'durationSeconds': _jsonNumber(clipMesh.durationSeconds),
    },
    'sharedBones': shared,
    'familiesCompatible': compatible,
    'restPoseDifferenceDegrees': _jsonNumber(difference),
    'willPlay': compatible && rigMatch(characterRig, clipRig),
    'verdict': verdict,
  };
}

/// Draws a model and hands back a PNG.
///
/// The rasteriser is the viewer's own ([rasterizeMesh], pure and synchronous),
/// so the picture a model is shown is the picture a person would see. A kit is
/// drawn one variant per slot rather than every part at once, for the same
/// reason the viewer does it: all of them together is an unreadable pile.
/// A drawn asset: the picture, and what went into it.
class RenderedAsset {
  const RenderedAsset({
    required this.asset,
    required this.mesh,
    required this.raster,
    required this.png,
  });

  final AssetItem asset;
  final MeshModel mesh;
  final RasterResult raster;
  final Uint8List png;
}

/// Draw one asset. The single place a picture of a model is produced.
///
/// Both callers matter and they have to agree. The bridge answers
/// `render_asset` with this, and the visual tagging queue embeds it -- and
/// the embedding is only meaningful if what was embedded is what the app
/// shows. One function is the only way to be sure of that; two that are
/// meant to match would drift the first time either was tuned.
Future<RenderedAsset> renderAsset(
  AssetItem asset, {
  required List<AssetItem> allAssets,
  int size = 512,
  double yaw = 0.6,
  double pitch = 0.35,
  double zoom = 1.0,
}) async {
  if (size < 64 || size > 2048) {
    throw const BridgeRequestException('size must be between 64 and 2048.');
  }

  final mesh = await loadMesh(asset, allAssets: allAssets);
  if (mesh.faces.isEmpty) {
    throw BridgeRequestException(
      '${asset.name} has no geometry to draw'
      '${mesh.isAnimationOnly ? ": it is an animation." : "."}',
    );
  }

  final slots = objectSlotsOf(mesh);
  final hidden = modelIsModularKit(mesh)
      ? hiddenObjectsFor(
          objectCount: mesh.objectNames.length,
          slots: slots,
          choice: List<int>.filled(slots.length, 0),
        )
      : null;

  // On a worker isolate even for a small model. [rasterizeMesh] is
  // synchronous, and both callers run on the isolate that draws the window:
  // a mech rasterised in place freezes Atlas for as long as it takes, in
  // front of a user who did not ask for a picture and cannot see why it
  // stopped. It matters more for the queue, which draws 31,000 of them.
  final raster = await rasterizeSceneInIsolate(
    RasterRequest(
      scene: RasterScene.fromMesh(mesh),
      yaw: yaw,
      pitch: pitch,
      zoom: zoom,
      width: size,
      height: size,
      renderMode: RenderMode.textured,
      lightingMode: LightingMode.corner,
      cullBackFaces: true,
      hiddenObjects: hidden,
    ),
  );

  final image = img.Image.fromBytes(
    width: raster.width,
    height: raster.height,
    bytes: raster.pixels.buffer,
    numChannels: 4,
  );
  return RenderedAsset(
    asset: asset,
    mesh: mesh,
    raster: raster,
    png: Uint8List.fromList(img.encodePng(image)),
  );
}

Future<Map<String, Object?>> bridgeRender(
  Map<String, Object?> payload,
  List<AssetItem> assets,
) async {
  final drawn = await renderAsset(
    bridgeFindAsset(payload['path'] as String?, assets),
    allAssets: assets,
    size: (payload['size'] as num?)?.toInt() ?? 512,
    yaw: (payload['yaw'] as num?)?.toDouble() ?? 0.6,
    pitch: (payload['pitch'] as num?)?.toDouble() ?? 0.35,
    zoom: (payload['zoom'] as num?)?.toDouble() ?? 1.0,
  );
  final raster = drawn.raster;

  return {
    'name': drawn.asset.name,
    'path': drawn.asset.path,
    'width': raster.width,
    'height': raster.height,
    'drawnFaces': raster.drawnFaces,
    'totalFaces': raster.totalFaces,
    // Not RasterResult.capped, which is true whenever any face went undrawn
    // -- including the back half of every closed model, culled on purpose.
    // Reported as "capped" that reads as a truncated mesh, which would have
    // the caller distrust a picture of the whole thing.
    'capped': raster.totalFaces > maxRenderedFaces,
    'faceLimit': maxRenderedFaces,
    'shape': bridgeModelShape(drawn.mesh),
    'png': base64Encode(drawn.png),
  };
}




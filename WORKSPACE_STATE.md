# Workspace State

Last updated: 2026-11-24
Project / engine: Not applicable — Flutter Windows desktop app (AssetAtlas).
  User directive 2026-11-14: no engine rule applies here; generic contract only.
Engine version: N/A
Playdate framework: N/A

## Progress
- 2026-11-24, rig correctness, on `fix/stage-1-correctness`. One plan document
  covering ten requested items (`docs/tasks/PLAN-2026-11-24-rigs-twins-formats-tagging.md`,
  committed `d7de2a6`), then four of its work packages:
  `82a175c` v1.10.45 `.uasset` no longer reaches the audio player;
  `0f1d356` v1.10.46 the search text survives a type change;
  `6097144` v1.10.47 bone lookup folds case after every exact form fails,
  plus `rigMatch` as the single match rule;
  v1.10.48 one rig classifier owned by `work/atlas_mcp/fixtures/rig_families.json`,
  a new `other` family, and unreal/sidekick compatibility. See DECISIONS.md
  RIG-001. 736 Dart tests, 407 Python tests, analyze clean.
- 2026-11-24, the rest of the plan, on `fix/stage-1-correctness`:
  `6f796f9` v1.10.49 WP5 rig signatures (schema v8: `rig_signature` and a
  `rig_bones` table), the model/animation lists and audition, and WP7 twins --
  a `.uasset` now draws its FBX twin;
  `f8051b7` v1.10.50 WP6 the authored texture (both Unity container formats),
  WP8 GLB and glTF through cgltf with DAE declined, and WP9 tagging modes plus
  the instrumentation that says whether a run is render-bound or embed-bound.
  852 Dart tests, 422 Python tests, analyze clean. DECISIONS.md RIG-001,
  FMT-001, TEX-001.
- 2026-11-24 the catalog was backfilled a second time for the signatures
  (backup `asset_atlas_native.db.before-rig-signatures`): 44,458 FBX read,
  2,355 of them rigged, **129 distinct rigs**, 12 of which cover all 796 clips.
- Verified in the running app at 1.10.50, through the bridge: the War Robot
  reports "1 of 1 materials textured, SciFiSpaceBase4 textured 2048x2048" and
  draws as a dark robot with blue panels. It read `flat colour, no texture`
  before.
- 2026-11-24 `6c4a940` find_animations answers from the `rig_family` column
  instead of re-reading files. It was returning nothing for every question --
  "None of the 9 clips looked at are on the sidekick rig" with 346 in the
  library -- because its prefilter pulls in never-read model rows. Measured
  after: 346 clips for the War Robot, 88 for the dog (all in its own pack),
  no file reads. WP5's MCP step brought forward; signatures still to come.
- 2026-11-24 Atlas rebuilt at 1.10.48 and left running. Before that the built
  exe was 1.10.44, which predates `other` and would have read those 244 files
  as "No rig". Verified through the bridge: inspect_model reports the robot as
  Unreal/48 bones, and rig_compatibility calls a Sidekick walk playable over
  28 shared bones while refusing a Polygon clip at 14.
- 2026-11-24 the `rig_family` column was re-filled under the new rule
  (`backfill_rigs.py --all`, authorised by the user that day, Atlas closed,
  catalog backed up to `asset_atlas_native.db.before-rig-rules-2`). 44,458 of
  44,463 FBX read in about 7 minutes; the 5 skipped are the rows already
  marked unreadable. Families now: none 42,103, sidekick 1,257, polygon 509,
  unreal 345, other 244. No clip is `none` any more -- the 91 that were, and
  13 mislabelled `polygon`, are the 104 `other` clips.
- `460af7a` Six MCP prompts for the common Unreal sequences (survey_the_library,
  set_up_a_level, import_a_model, animate_a_character, dress_a_character,
  choose_a_build). 13 tests. Verified over stdio.
- `e1b6e9c` Probe/classification fix: concurrent pipe drain in
  `runMeshImporter`, guarded `stdin.close()`, and `classifyFbxChunk` no longer
  records our own failure as `'unreadable'` in the catalog. 414 Dart tests,
  analyze clean. Version 1.10.29.
- `a1b37b8` Adopted the new behaviour contract, `.claude/` agents/skills/rules,
  and continuity documents. Previous instructions kept as `CLAUDE.old.md`.
- 2026-12-01: 1.10.54 built and verified running, on Mike's instruction.
  `flutter build windows --release` in 94.9 s, exit 0. The binary launched,
  wrote its bridge descriptor at version 1.10.54, and `/health` reported
  480,826 assets: 4,286 ms on the first call (during catalog load) and 6 ms
  at idle 45 s later, still serving. That the rows on screen are right is
  covered by tests, not by this check: the release build writes no FBX log
  and the bridge has no list route, so nothing observable reports what the
  list rendered.
- 2026-11-30: incremental filtering (PERF-006), both steps Mike approved.
  Step 1 lifted the filter predicate out of its closure into
  `AssetFilterPass`, unchanged. Step 2 added `AssetListView`, which patches
  the row a change affects instead of re-deriving both lists: 4.0 ms per
  changed asset against 1,415 ms, measured on the real catalog. A burst is
  spliced when small and merged in one pass when large, at a crossover
  measured at about five changed assets. `flutter analyze` clean,
  `flutter test` 922 passed / 40 skipped / 0 failed. The lists are no
  longer rebuilt for a verdict, so PERF-004's coalescer and PERF-005's
  debounce now cap something cheap rather than something expensive.
- 2026-11-29 (later): 1.10.53 built and running (480,826 assets, `/health`
  2 ms at idle), and the temp-directory leak fixed (HYG-001): `%TEMP%` held
  5,889 `atlas-*` directories, 50.5 MB, oldest 2026-11-13. Cause was two
  layered ones -- 20 of 24 mkdtemp sites never cleaned up, and the four
  that tried were refused because `with` on a sqlite connection does not
  close it. The three Python suites now grow `%TEMP%` by 0 per run (was
  21), 451 tests passing. The existing 5,889 directories are still there:
  Mike's to remove.
- 2026-11-29: PR #4 opened for the five fixes below and green on CI
  (checkout bumped to v7 for the Node 20 deprecation, workflow_dispatch
  added so a branch without a pull request can still be built). Then the
  filter lag Mike reported: the search box was debounced at 120 ms, shorter
  than an ordinary gap inside typing, so nearly every letter started a
  485 ms pass on the UI thread. Both typing-driven filters now wait 400 ms
  after the last keystroke (PERF-005), with a widget-level regression test
  verified failing at 120 ms.
- 2026-11-25 (late): the "visual tagging has not been started" note and the
  model that would not load, both investigated against the running app and
  both fixed. Tagging was in fact complete -- `tag_assets.py --dry-run`:
  48,137 distinct models selected, 48,131 embedded, 0 to do, 6 given up over
  a store of 138,747 vectors (48,148 `render`, 90,599 `image`). The strip's
  idle text only ever meant "no run in this process". The load was starved,
  not slow: the importer child was alive 12 minutes on 0.25 s of CPU while
  the window's thread took 557 CPU-seconds, and `/health` on the bridge
  answered in 3,297-7,480 ms, which is the gap between turns of the event
  loop. The same file imports in 0.31 s and prints 5.3 MB of JSON; a Windows
  pipe holds 64 KB, so the drain needed 60+ turns. Four changes, 28 new
  tests: the full import drains on a worker isolate (PERF-002), the animation
  player poses once per clip frame rather than once per vsync (PERF-003),
  `UiStallWatchdog` logs any block over 750 ms with a tally of the stages
  that ran (OBS-001), the strip reads the store instead of guessing
  (TAG-002), and the texture filter's lazy validation refreshes the list once
  per burst rather than once per file (PERF-004) -- which is what the thread
  was burning on. `flutter analyze` clean, `flutter test` 896 passed /
  39 skipped.
  **Not yet built into the running app: 1.10.51 is still the one on screen.**
- Embedding store implemented: `work/atlas_mcp/embedding_store.py`, 32 tests
  passing. Validated at full scale (13,933 × 768): append 579 ms, `matrix()`
  16 ms cold / 0 ms warm, 44.3 MB on disk. **Uncommitted.**

## Plans
- Approved: storage design EMB-001 (flat file + SQLite index, outside the
  catalog); search in a native helper EMB-002.
- Blocked, needs approval: onnxruntime + SigLIP 2 weights for
  `asset_atlas_tagger.exe`, and the installer size change that implies.
- **Next, and now evidence-backed as the only workable route:** the in-Atlas
  tagging queue (`startAssetTagging`). EMB-003 established that the
  texture-to-model link can only come from Atlas, so the queue is not merely
  the convenient place for tagging, it is the only place the link exists.
  Design not yet proposed in detail; needs approval before building.
- Proposed, unapproved: EMB-004, persist the average texture colour that
  `averageImageColor` already computes, which answers colour queries with no
  model at all.
- 2026-11-25: **PR #3 is merged** -- `c9035b9` on `main`, 21 commits from
  `fix/stage-1-correctness`, after CI failed once on an analyze info in a new
  test file and passed on the fix. Everything in this file down to v1.10.51
  is now on `main`. New work branches from `main`.
- Open from earlier: both backfills are done -- see
  Progress. The library rescan is **done**, verified 2026-11-25: the two
  INTERFACE HUD sprite packs that the rules-v2 catalog was missing hold
  2,127 and 1,183 rows, which is exactly the 3,310 PNG recorded as absent,
  and 484 archives are indexed.
- The plan's nine work packages are all implemented. WP9 step 1 and the
  re-embedding are now done too (2026-11-25, below). What it still leaves
  open, by its own text: grid collapsing of twins, and reading inside a
  `.uasset` for its class.
- 2026-11-25, with the machine free: the four modes were timed, the two
  stages behind them measured, and the models whose picture WP6 changed were
  re-embedded. `9e78d17` added `--force`, `3fd8b1a` and `aac137f` removed
  three per-model walks of the 480,826-row catalog and a per-model 2048x2048
  PNG decode that my own WP6 work had introduced. Measured on this machine:
  bridge render 372 ms, embed 478/263/154/132 ms at 1/2/6/10 threads, warm
  pack end to end 760 ms a model, library order about 4 s a model. The thread
  count is the dial; lanes alone change nothing because four lanes queue
  behind one worker.
- The re-embed: `find_changed_models.py` probed all 43,662 mesh FBX and found
  **7,148 (16%)** whose own file names no texture -- exactly the models WP6
  now draws with the pack's atlas. `tag_assets.py --force --threads 10
  --ids-file` took that list: **6,335 embedded in 68 min (645 ms each), 0
  failed**. The 813 ids it did not take are duplicate-group siblings that
  `candidates()` never offers -- it returns `min(id)` per `(lower(name),
  size)` group -- and 795 of the 796 without a vector have a sibling that
  carries one. The one real gap was `glass.fbx` (Kenney Food Kit), now fixed
  and embedded -- see below.
- 2026-11-25, v1.10.51 on `fix/stage-1-correctness`, three things:
  - `88f13df` the importer no longer prints bare `nan` into its JSON. JSON has
    no NaN, so a model carrying one was unreadable rather than slightly wrong.
    Every float in both readers goes through `json_double` (shared header
    `windows/runner/json_number.h`). glass.fbx reads now; its three recorded
    failures were cleared and it embedded, so **48,131 models have a vector**
    and six given-up models remain, all genuinely unreadable.
  - `b5b5a65` the 30-to-60 second stall Mike hit (All + `war_robot_01`,
    select, switch to Character). Measured, not guessed, against the real
    catalog: `twinIndexFor` 4,706 ms, `findInferredTexture` 4,204 ms,
    `sortAssets` 6,726 ms, a filter pass 627 ms -- now 728 / 1,562 / 1,734 /
    423 ms. Causes: a `RegExp` constructed per asset in three functions, a
    `lastIndexOf(RegExp)` separator search worth 2.6 s on its own, sort keys
    built inside the comparator, and a sorted list keyed on an epoch that
    three unrelated things bump. See DECISIONS.md PERF-001.
  - `b5b5a65` also collapses a model's versions into one row: 480,826 files
    in 360,814 rows, 29,930 of them standing for more than one. Mike chose
    the grouping (same pack and same name, across formats and engine
    versions) and chose it on by default. See DECISIONS.md LIST-001.
  - **The Windows binary is not rebuilt**: Atlas 1.10.50 was running and
    holds `asset_atlas_native.exe`, so `flutter build windows` fails to link.
    The importer exe *is* rebuilt. Mike has to close Atlas for the app build.
- WP3's by-eye acceptance was done offline rather than in the app: the robot
  posed by a Sidekick idle and a forward walk, rendered through Atlas's own
  pose-and-rasterise path, with the controls unchanged. Watching it in the
  window itself is the one check nobody has run.

## Problems
- Auto-fix could not be enabled for PR #4: the desktop app refuses, saying
  the repository could not be matched to this session's folders. Mike can
  link it himself from the PR bar ("Linked by Claude" on its row). Until
  then a CI failure on that pull request will not wake this session.
- The UI thread burn of 2026-11-25 is **diagnosed and fixed** (PERF-004): the
  texture filter's lazy validation refreshed the whole list per file. The
  evidence fits it exactly -- continuous for 50+ minutes, event-loop turns
  3.3-7.5 s apart (one refresh is about 1.3 s, 3 s in `type` mode), and no
  subprocess running, because a verdict for a non-FBX model needs none. Mike
  confirmed a model in the 3D preview and no animation clip open, which rules
  out the player. Not directly observed in the running process: nothing in
  1.10.51 could report it, which is what OBS-001 is for. If a block is
  reported again, read `logs/asset_atlas_fbx.log` for "UI thread blocked for"
  and the stage tally on that line.
- **Fixed** (PERF-006, 2026-11-30): a list refresh cost 1,415 ms of UI
  thread and a change to one asset paid all of it. It now patches the row
  that change affects, at 4.0 ms per changed asset. What is left is a floor:
  a burst large enough to take the single-pass path costs 23.9 ms whatever
  it carries, because that path rebuilds two 360,814-entry lists. A
  structure with cheap insertion would remove it; nothing suggests it is
  worth that yet.
- Animated frames are still rasterised on the UI isolate, by design: the
  worker would need the geometry every frame. The real fix is to send it the
  posed positions instead and is not done.
- Thumbnail rendering still flattens and rasterises on the UI isolate. Moving
  it is blocked on the same thing: `MeshModel` holds `ui.Image` textures,
  which cannot cross an isolate boundary, so the expensive flatten has to
  happen where the mesh is.
- The catalog contains Unity's generated `Library/PackageCache` trees as if
  they were art -- the file in tonight's report is a Cinemachine sample.
  `ignoredFolderNames` skips `intermediate`, `saved` and `binaries` but not
  `library` or `packagecache`. Not changed: it would alter what a rescan
  keeps, which is Mike's call. Row count **Unknown** (the catalog was locked
  by the wedged app when it was asked).
- The stall fix leaves three stages still above a second on the UI thread:
  `sortAssets` 1,734 ms (once per catalog and sort mode), the Unity and
  texture index builds behind `findInferredTexture` 1,562 ms (once per
  catalog, paid by whoever clicks first), and `collapseAssetVersions` 222 ms
  per filter pass once its keys are cached. Nothing here is a freeze any
  more, but none of it is off the UI thread either.
- `embeddings.f32` is append-only, so a forced re-embed leaves the old rows
  behind: 145,442 rows in the file against 138,746 in the index, about 20 MB
  of 447 MB now dead. Harmless but it will only grow with each forced pass;
  there is no compaction.
- Standing Flutter gate (`flutter analyze` + `flutter test`) conflicts with
  the new contract: `CLAUDE.old.md` makes it mandatory before every commit,
  the contract requires approval before commands that write output. Unresolved.
- `CLAUDE.old.md` holds Atlas-specific knowledge that is no longer on the
  automatically loaded path. See ARCHITECTURE.md "Known discrepancies".
- Installer size for the tagger's dependencies is **Unknown**; order
  100–400 MB, unmeasured.

## User Directives
- 2026-12-01: "bump to 1.10.54 and build it, if it is working, commit and
  push changes" — approval for the version bump, the release build,
  and the commit and push. Done: 1.10.54+70, built, verified over the
  bridge, pushed.
- 2026-11-30: "do both steps, you have approval to run tests" — approval
  for PERF-006, both steps of the plan, and for running `flutter analyze`,
  `flutter test` and the real-catalog benchmark. No app build was asked for
  at the time; 1.10.54 was built the next day on a separate instruction.
- 2026-11-29: "fix the temp directory leak" — approval for HYG-001.
  Deleting the 5,889 directories already on disk was not asked for and was
  not done.
- 2026-11-29: "the actual filter should wait until the user has stopped
  typing before attempting to filter" — approval for PERF-005. Also:
  turn Auto-fix on for PR #4, which the app refused (see Problems).
- 2026-11-25 (late): "Investigate and fix the issues you find" -- approval for
  the four fixes above, and for the investigation that found them. Stopping
  the wedged app was asked for and refused by the sandbox, so the build is
  waiting on Mike closing Atlas.
- 2026-11-25: collapse the versions of one asset into one row in the list.
  Mike chose the grouping -- same pack and same name, across formats and
  engine versions -- and chose it on by default, with a toggle.
- 2026-11-25: "the machine is free, run the tagging" -- lifts the 11-24 hold
  for that run only. The hold stands again by default.
- 2026-11-24: no full tagging or embedding run while the user is working on
  this machine. Small scoped tests are fine; ask before anything long.
- 2026-11-24: the catalog rig backfill may be run once the code is right,
  with Atlas closed and the user told afterwards.
- 2026-11-24: read `.unitypackage` for the authored texture chain (approved);
  vendor `cgltf` for GLB and glTF (approved); do not write a DAE reader
  (declined -- every DAE has a twin that already draws).
- 2026-11-24: `none` and `other` are different rig answers, and a clip may
  drive a character across the unreal/sidekick pair. Existing tests that
  encoded the old meaning were changed with explicit approval.
- Approve a bounded design before anything new is built.
- Confirm architecture or data changes before anything is checked in.
- No engine rule for this repository; generic rules apply.
- Asset tagging must be runnable from inside Atlas on a newly added folder,
  queued on a thread, leaving CPU for other work on the machine.
- Texture-derived tags are supplemental; renders of the geometry are primary.
- Cache embeddings after the first pass.
- Atlas and the MCP must use the same algorithm; Dart calls the same exe
  rather than reimplementing ranking.

## Decisions
- PERF-002 Accepted — the UI isolate never waits on a subprocess pipe.
- PERF-003 Accepted — one pose per clip frame, not one per display frame.
- OBS-001 Accepted — the app names the stage that froze it.
- TAG-002 Accepted — the tagging strip reports the store, not this process.
- PERF-004 Accepted — one list refresh per sweep of texture verdicts.
- PERF-005 Accepted — typing-driven filters wait for the typist (400 ms).
- HYG-001 Accepted — the catalog handle and the embedder's child are closed.
- PERF-006 Accepted — a changed asset patches the list instead of re-deriving it.
- EMB-001 Accepted — embeddings in a flat file beside the catalog, not in it.
- EMB-002 Accepted in principle — similarity search in a native helper.
- EMB-003 Accepted on evidence — the texture-to-model link comes from
  Atlas; the Python-side join was killed at 29.1% against a 70% bar.
- EMB-005 Accepted — Atlas and the MCP call the same executable, ranking
  included; no caller ranks, tokenises, or resizes.
- EMB-004 Proposed — persist the average texture colour already computed.
- Rejected: vector database (FAISS/sqlite-vss/Chroma) at this scale.

## Automation Opportunities
| Repeated task | Frequency/evidence | Proposed script/skill/test | Benefit | Status |
|---|---|---|---|---|
| Measuring storage/throughput options before a design choice | Twice this session (storage benchmark, importer timing) | Reusable micro-benchmark harness under `work/atlas_mcp/` | Keeps "supported measurements" cheap to produce | Not proposed — twice is not yet a pattern |

## References
- Catalog (read-only): `%APPDATA%/com.example/asset_atlas_native/asset_atlas_native.db`
- Verified inventory: 73,865 rows; 27,652 FBX (99.5% zipped); 13,933 distinct
  FBX by name+size; 19,134 OBJ; 2,143 PNG; 24,894 uasset/umap.
- Verified per-asset cost, zipped FBX via `--stdin`: inflate 1 ms median,
  `--summary` 18 ms, full import 18 ms median / 42 ms max.
- PR: https://github.com/TheMikaus/AssetAtlas/pull/3 (open, branch
  `fix/stage-1-correctness`)
- Prior instructions: `CLAUDE.old.md`

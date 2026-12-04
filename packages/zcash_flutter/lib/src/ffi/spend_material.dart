import 'package:zcash/zcash.dart';

import 'address_utils.dart';
import 'native_result.dart';
import 'zcash_ffi_bindings.dart';

/// Supplies one continuous compact-block range and scans it natively.
///
/// Keeping the source explicit makes the chain reads testable while ensuring
/// the acquisition routine, rather than an application caller, controls the
/// range and all reorg checks.
abstract interface class ZcashSpendMaterialSource {
  String get network;

  Future<ZcashLightwalletdScanSource> fetchRange(int start, int end);

  Future<TreeState> fetchTreeState(int height);

  Future<ZcashScanResult> scan(ScanInputEnvelope input);
}

/// A source whose server reports the roots of the complete subtrees of a
/// note commitment tree.
///
/// With them [acquireNativeSpendMaterial] reads the blocks of an old note's
/// own subtree only, and not every block since the note.
abstract interface class ZcashSubtreeRootSource {
  /// Every complete subtree of the tree of [pool], from the first.
  Future<List<ZcashSubtreeRoot>> fetchSubtreeRoots(String pool);
}

/// A lightwalletd-backed source whose scan is performed by zcash_ffi.
class NativeLightwalletdSpendMaterialSource
    implements ZcashSpendMaterialSource, ZcashSubtreeRootSource {
  NativeLightwalletdSpendMaterialSource({
    required this.client,
    required this.ufvk,
    required ZcashNetwork network,
    ZcashFfiBindings? bindings,
  }) : network = network.ffiLabel,
       _bindings = bindings;

  final LightwalletdClient client;
  final String ufvk;

  @override
  final String network;

  final ZcashFfiBindings? _bindings;

  @override
  Future<ZcashLightwalletdScanSource> fetchRange(int start, int end) async =>
      ZcashLightwalletdScanSource(
        await client.getBlockRangeByHeight(start, end).toList(),
      );

  @override
  Future<TreeState> fetchTreeState(int height) async =>
      treeStateFromLightwalletd(await client.getTreeStateAtHeight(height));

  @override
  Future<List<ZcashSubtreeRoot>> fetchSubtreeRoots(String pool) =>
      client.getCompleteSubtreeRoots(pool);

  @override
  Future<ZcashScanResult> scan(ScanInputEnvelope input) async {
    final ffi = _bindings ?? ZcashFfiBindings.instance;
    const context = 'scan_compact_blocks/spend_material';
    return ZcashScanResult.fromJson(
      parseNativeJsonObject(
        ffi.scanCompactBlocksRaw(ufvk, network, input.encode()),
        context: context,
        redactSensitive: [ufvk],
      ),
      context: context,
      redactSensitive: [ufvk],
      allowExperimentalOrchardNotes: true,
    );
  }
}

/// How many blocks [acquireNativeSpendMaterial] downloads and scans at once.
const defaultSpendMaterialChunkBlocks = 1000;

/// The leaves of a subtree a server reports a root for, as a power of two.
const _subtreeHeight = 16;

/// Reacquires witnesses and note reconstruction fields for one build that
/// spends notes of the request's pool.
///
/// The blocks from a note to the anchor are read [chunkBlocks] at a time,
/// with the witnesses of each piece carried into the next, so that their
/// number is not bounded by memory. [onProgress] is told how many of the
/// blocks to read have been scanned.
///
/// When the [source] is a [ZcashSubtreeRootSource], the blocks of a note are
/// read only to the end of the note's own subtree of 2^16 leaves, if the
/// anchor is more than a piece beyond it. The rest of the witness is made of
/// the roots of the later subtrees, which are accepted only if they hash,
/// with the tree state at the anchor, to the root of that tree. The blocks
/// between one note's subtree and the next note are then not read, so a spend
/// of a selected note in them is seen only by the wallet's own sync.
///
/// The material's scan also carries the roots of the other shielded trees at
/// the anchor, as the node's tree state gives them: a transaction that spends
/// from one pool into another names a root of each. Such a root is null when
/// its tree is empty.
///
/// When the wallet keeps the witnesses of its Ironwood notes (see
/// [ZcashWalletSyncState.keepIronwoodWitnesses]) and the request is anchored
/// where they are rooted, no block is read but the anchor's: the kept
/// witnesses are checked against the node's tree there. A wallet without
/// them, or one whose witnesses the node's tree does not bear out, has them
/// acquired as above.
///
/// The wallet remains untouched. The returned material is intentionally not a
/// serializable wallet model and should be discarded after transaction build.
Future<ZcashSpendMaterial> acquireNativeSpendMaterial({
  required ZcashWalletSyncState wallet,
  required ZcashSpendMaterialRequest request,
  required ZcashSpendMaterialSource source,
  int chunkBlocks = defaultSpendMaterialChunkBlocks,
  void Function(int scannedBlocks, int totalBlocks)? onProgress,
}) async {
  if (chunkBlocks < 1) {
    throw ArgumentError.value(chunkBlocks, 'chunkBlocks', 'must be positive');
  }
  final pool = request.pool;
  final anchorHeight = request.anchorHeight;
  _requireWalletSelection(wallet, request);

  final start = request.earliestNoteHeight;
  if (start == 0) {
    throw ZcashModelException(
      'a note at height zero has no preceding tree state from which a '
      'continuous witness scan can begin',
    );
  }
  final kept = await _fromKeptWitnesses(wallet, request, source);
  if (kept != null) return kept;
  final wanted = {
    for (final identity in request.noteIdentities) identity.key: identity,
  };
  final watched = ZcashWatchedNullifiers.forPool(
    pool,
    request.noteIdentities.map((identity) => identity.nullifier),
  );

  final subtrees = await _subtreesBelow(source, pool, anchorHeight);
  final ranges = _rangesToScan(
    request.noteIdentities,
    subtrees,
    anchorHeight: anchorHeight,
    chunkBlocks: chunkBlocks,
  );
  final total = ranges.fold(
    0,
    (sum, range) => sum + range.end - range.start + 1,
  );

  // The witnesses of the selected notes, by note key, each rooted at the end
  // of the range its note was found in.
  final witnesses = <String, String>{};
  final found = <String, ZcashScannedNote>{};
  final spends = <ZcashObservedSpend>[];
  final diagnostics = <ZcashScanBlockDiagnostic>[];
  var scannedBlocks = 0;
  late ZcashLightwalletdScanSource served;
  late TreeState anchorState;
  late ZcashScanResult scanned;
  for (final range in ranges) {
    var cursor = ZcashLightwalletdSyncCursor.fromTreeState(
      await source.fetchTreeState(range.start - 1),
    );
    // The witnesses found in this range so far, rooted at the end of its
    // last piece.
    var carried = <String, String>{};
    for (var from = range.start; from <= range.end; from += chunkBlocks) {
      final to = from + chunkBlocks - 1 < range.end
          ? from + chunkBlocks - 1
          : range.end;
      served = await source.fetchRange(from, to);
      final envelope = cursor.scanInputFor(
        served,
        network: source.network,
        includeSaplingWitnesses: pool == 'sapling',
        includeOrchardWitnesses: pool != 'sapling',
        watchedNullifiers: watched,
        trackedWitnesses: ZcashTrackedWitnesses.forPool(pool, carried),
      );
      anchorState = await source.fetchTreeState(to);
      cursor = cursor.advance(scanned: served, treeState: anchorState);
      scanned = await source.scan(envelope);

      final reported = scanned.scannedHeightRange;
      if (reported == null ||
          reported.start != from ||
          reported.end != to ||
          scanned.scannedBlocks != served.blocks.length ||
          ZcashSpendMaterial.anchorOf(scanned, pool) == null) {
        throw ZcashModelException(
          'native spend-material acquisition must report the exact continuous '
          'range from the earliest selected note through the requested $pool '
          'anchor, and the resulting $pool root',
        );
      }
      final advanced =
          scanned.advancedWitnesses?.forPoolNamed(pool) ??
          const <String, String>{};
      if (advanced.length != carried.length ||
          carried.keys.any((key) => !advanced.containsKey(key))) {
        throw ZcashModelException(
          'the native scan did not advance the witnesses it was given, so the '
          'witnesses of the earlier blocks cannot be carried to the anchor',
        );
      }
      carried = {...advanced};
      for (final note in scanned.notes) {
        final key = '${note.tx}:${note.output}';
        if (note.pool != pool || !wanted.containsKey(key)) continue;
        final witness = note.witness;
        if (found.containsKey(key) || witness == null) {
          throw ZcashModelException(
            'the reacquired $pool note is missing its witness or was found '
            'twice in the continuous range',
          );
        }
        found[key] = note;
        carried[key] = witness;
      }
      spends.addAll(scanned.spends);
      diagnostics.addAll(scanned.diagnostics);
      scannedBlocks += scanned.scannedBlocks;
      onProgress?.call(scannedBlocks, total);
    }
    witnesses.addAll(carried);
  }

  // The scan stopped short of the anchor when the last note's witness is to
  // be completed from subtree roots.
  final reachedAnchor = ranges.last.end == anchorHeight;
  if (!reachedAnchor) {
    served = await source.fetchRange(anchorHeight, anchorHeight);
    anchorState = await source.fetchTreeState(anchorHeight);
    if (served.blocks.length != 1 || anchorState.height != anchorHeight) {
      throw ZcashModelException(
        'the server did not return the anchor block and its tree state',
      );
    }
  }
  final completing = ranges.any((range) => range.end != anchorHeight);
  final boundary = await _requireExactAnchor(
    source: source,
    pool: pool,
    scannedRoot: reachedAnchor
        ? ZcashSpendMaterial.anchorOf(scanned, pool)
        : null,
    anchorState: anchorState,
    witnesses: completing ? witnesses : null,
    subtrees: completing ? subtrees : null,
  );
  if (completing) {
    final completed =
        boundary.advancedWitnesses?.forPoolNamed(pool) ??
        const <String, String>{};
    if (completed.length != witnesses.length ||
        witnesses.keys.any((key) => !completed.containsKey(key))) {
      throw ZcashModelException(
        'the native scan did not complete the witnesses it was given from '
        'the subtree roots',
      );
    }
    witnesses
      ..clear()
      ..addAll(completed);
  }

  final whole = ZcashScanResult(
    scannedBlocks: scannedBlocks,
    discoveredNotes: found.length,
    totalValue: found.values.fold(0, (sum, note) => sum + note.value),
    notes: [
      for (final entry in found.entries)
        if (witnesses[entry.key] case final witness?)
          _withWitness(entry.value, witness),
    ],
    spends: spends,
    scannedHeightRange: CompactBlockScanRange(start: start, end: anchorHeight),
    orderedBlocks: scannedBlocks,
    diagnostics: diagnostics,
    orchardActions: scanned.orchardActions,
    saplingAnchor: boundary.saplingAnchor,
    orchardAnchor: boundary.orchardAnchor,
    ironwoodAnchor: boundary.ironwoodAnchor,
  );

  final selected = _requireExactSelectedNotes(whole, request);
  _requireStillUnspent(whole, request);

  await _requireUnchangedAnchor(
    source: source,
    request: request,
    served: served,
    anchorState: anchorState,
  );

  final buildScan = ZcashScanResult(
    scannedBlocks: whole.scannedBlocks,
    discoveredNotes: selected.length,
    totalValue: selected.fold(0, (sum, note) => sum + note.value),
    notes: selected,
    scannedHeightRange: whole.scannedHeightRange,
    orderedBlocks: whole.orderedBlocks,
    diagnostics: whole.diagnostics,
    orchardActions: whole.orchardActions,
    saplingAnchor: whole.saplingAnchor,
    orchardAnchor: whole.orchardAnchor,
    ironwoodAnchor: whole.ironwoodAnchor,
  );
  return ZcashSpendMaterial.verified(
    accountFingerprint: request.accountFingerprint,
    pool: pool,
    anchorHeight: anchorHeight,
    anchorBlockHash: served.lastBlockHash!,
    scan: buildScan,
  );
}

/// The material of a request anchored where the wallet's kept witnesses are
/// rooted, or null when the wallet has none for it or the node's tree at
/// the anchor does not bear them out.
Future<ZcashSpendMaterial?> _fromKeptWitnesses(
  ZcashWalletSyncState wallet,
  ZcashSpendMaterialRequest request,
  ZcashSpendMaterialSource source,
) async {
  final anchorHeight = request.anchorHeight;
  if (request.pool != 'ironwood' || wallet.witnessedThrough != anchorHeight) {
    return null;
  }
  final stored = {
    for (final note in wallet.ironwood.notes) '${note.tx}:${note.output}': note,
  };
  final witnesses = <String, String>{};
  for (final identity in request.noteIdentities) {
    final witness = stored[identity.key]?.witness;
    if (witness == null) return null;
    witnesses[identity.key] = witness;
  }

  final served = await source.fetchRange(anchorHeight, anchorHeight);
  final anchorState = await source.fetchTreeState(anchorHeight);
  if (served.blocks.length != 1 ||
      served.heights.single != anchorHeight ||
      anchorState.height != anchorHeight ||
      // The witnesses were made on another chain.
      served.lastBlockHash == null ||
      served.lastBlockHash != wallet.witnessedBlockHash) {
    return null;
  }
  final ZcashScanResult boundary;
  try {
    // The scan refuses a witness that is not rooted at this tree.
    boundary = await _requireExactAnchor(
      source: source,
      pool: 'ironwood',
      scannedRoot: null,
      anchorState: anchorState,
      witnesses: witnesses,
    );
  } on Exception {
    return null;
  } on StateError {
    return null;
  }
  final checked =
      boundary.advancedWitnesses?.ironwood ?? const <String, String>{};
  if (checked.length != witnesses.length ||
      witnesses.keys.any((id) => !checked.containsKey(id))) {
    return null;
  }

  final notes = [
    for (final identity in request.noteIdentities)
      _withWitness(stored[identity.key]!, checked[identity.key]!),
  ];
  final whole = ZcashScanResult(
    scannedBlocks: 0,
    discoveredNotes: notes.length,
    totalValue: notes.fold(0, (sum, note) => sum + note.value),
    notes: notes,
    scannedHeightRange: CompactBlockScanRange(
      start: request.earliestNoteHeight,
      end: anchorHeight,
    ),
    orderedBlocks: 0,
    saplingAnchor: boundary.saplingAnchor,
    orchardAnchor: boundary.orchardAnchor,
    ironwoodAnchor: boundary.ironwoodAnchor,
  );
  final List<ZcashScannedNote> selected;
  try {
    selected = _requireExactSelectedNotes(whole, request);
  } on ZcashModelException {
    return null;
  }
  await _requireUnchangedAnchor(
    source: source,
    request: request,
    served: served,
    anchorState: anchorState,
  );
  return ZcashSpendMaterial.verified(
    accountFingerprint: request.accountFingerprint,
    pool: 'ironwood',
    anchorHeight: anchorHeight,
    anchorBlockHash: served.lastBlockHash!,
    scan: ZcashScanResult(
      scannedBlocks: 0,
      discoveredNotes: selected.length,
      totalValue: whole.totalValue,
      notes: selected,
      scannedHeightRange: whole.scannedHeightRange,
      orderedBlocks: 0,
      saplingAnchor: whole.saplingAnchor,
      orchardAnchor: whole.orchardAnchor,
      ironwoodAnchor: whole.ironwoodAnchor,
    ),
  );
}

/// The subtrees of the pool's tree that were complete at [anchorHeight], or
/// none when the source reports none.
Future<List<ZcashSubtreeRoot>> _subtreesBelow(
  ZcashSpendMaterialSource source,
  String pool,
  int anchorHeight,
) async {
  if (source is! ZcashSubtreeRootSource) return const [];
  final List<ZcashSubtreeRoot> reported;
  try {
    reported = await (source as ZcashSubtreeRootSource).fetchSubtreeRoots(pool);
  } on Exception {
    // A server without them: every block since the note is read instead.
    return const [];
  }
  final complete = <ZcashSubtreeRoot>[];
  for (final subtree in reported) {
    if (subtree.completingHeight > anchorHeight ||
        (complete.isNotEmpty &&
            subtree.completingHeight < complete.last.completingHeight)) {
      break;
    }
    complete.add(subtree);
  }
  return complete;
}

/// The block ranges to scan for [notes], in order and apart: from each note
/// to the anchor, or to the block that completed the note's subtree when the
/// anchor is more than a piece beyond it. Ranges less than a piece apart are
/// joined.
List<({int start, int end})> _rangesToScan(
  List<ZcashSpendNoteIdentity> notes,
  List<ZcashSubtreeRoot> subtrees, {
  required int anchorHeight,
  required int chunkBlocks,
}) {
  final wanted = [
    for (final note in notes)
      (
        start: note.height,
        end: () {
          final subtree = note.commitmentPosition >> _subtreeHeight;
          if (subtree >= subtrees.length) return anchorHeight;
          final completed = subtrees[subtree].completingHeight;
          return completed >= note.height &&
                  anchorHeight - completed > chunkBlocks
              ? completed
              : anchorHeight;
        }(),
      ),
  ]..sort((a, b) => a.start.compareTo(b.start));
  final ranges = <({int start, int end})>[];
  for (final range in wanted) {
    if (ranges.isNotEmpty && range.start - ranges.last.end <= chunkBlocks) {
      final last = ranges.removeLast();
      ranges.add((
        start: last.start,
        end: range.end > last.end ? range.end : last.end,
      ));
    } else {
      ranges.add(range);
    }
  }
  return ranges;
}

ZcashScannedNote _withWitness(ZcashScannedNote note, String witness) =>
    ZcashScannedNote(
      height: note.height,
      tx: note.tx,
      output: note.output,
      value: note.value,
      pool: note.pool,
      nullifier: note.nullifier,
      commitmentPosition: note.commitmentPosition,
      isChange: note.isChange,
      witness: witness,
      recipient: note.recipient,
      rseed: note.rseed,
      rcm: note.rcm,
      rho: note.rho,
      noteVersion: note.noteVersion,
      blockHash: note.blockHash,
    );

String? _frontierOf(TreeState state, String pool) => switch (pool) {
  'sapling' => state.sapling?.finalState,
  'orchard' => state.orchard?.finalState,
  _ => state.ironwood?.finalState,
};

/// The scan's root has to be the root of the node's tree at the anchor,
/// which a scan of no blocks derives from the tree state. Returns that scan,
/// with the roots of all three trees there.
///
/// Given [witnesses] and [subtrees], that scan also completes the witnesses
/// that stop at the end of their note's subtree, and refuses one that is
/// then not rooted at the node's tree.
Future<ZcashScanResult> _requireExactAnchor({
  required ZcashSpendMaterialSource source,
  required String pool,
  required String? scannedRoot,
  required TreeState anchorState,
  Map<String, String>? witnesses,
  List<ZcashSubtreeRoot>? subtrees,
}) async {
  final frontier = _frontierOf(anchorState, pool);
  if (frontier == null || frontier.isEmpty) {
    throw ZcashModelException(
      'the requested $pool anchor tree has no frontier, so the scan root '
      'cannot be tied to the node tree at that height',
    );
  }
  String? present(String name) {
    final other = _frontierOf(anchorState, name);
    return other == null || other.isEmpty ? null : other;
  }

  final sapling = present('sapling');
  final boundary = await source.scan(
    ScanInputEnvelope(
      network: source.network,
      includeSaplingWitnesses: sapling != null,
      includeOrchardWitnesses: true,
      priorSaplingFrontier: sapling,
      priorOrchardFrontier: present('orchard'),
      priorIronwoodFrontier: present('ironwood'),
      trackedWitnesses: witnesses == null
          ? null
          : ZcashTrackedWitnesses.forPool(pool, witnesses),
      subtreeRoots: subtrees == null
          ? null
          : ZcashSubtreeRoots.forPool(pool, [
              for (final subtree in subtrees) subtree.rootHex,
            ]),
      blocks: const [],
    ),
  );
  final root = ZcashSpendMaterial.anchorOf(boundary, pool);
  if (boundary.scannedBlocks != 0 ||
      root == null ||
      (scannedRoot != null && root != scannedRoot)) {
    throw ZcashModelException(
      'the continuous scan reported a $pool anchor root that is not the '
      'exact root independently derived from the anchor tree state',
    );
  }
  return boundary;
}

void _requireWalletSelection(
  ZcashWalletSyncState wallet,
  ZcashSpendMaterialRequest request,
) {
  final pool = request.pool;
  final (fingerprint, notes, storedSpends) = switch (pool) {
    'sapling' => (
      wallet.sapling.accountFingerprint,
      wallet.sapling.notes,
      wallet.sapling.spends,
    ),
    'orchard' => (
      wallet.orchard.accountFingerprint,
      wallet.orchard.notes,
      wallet.orchard.spends,
    ),
    _ => (
      wallet.ironwood.accountFingerprint,
      wallet.ironwood.notes,
      wallet.ironwood.spends,
    ),
  };
  if (request.accountFingerprint != wallet.accountFingerprint ||
      fingerprint != wallet.accountFingerprint) {
    throw ZcashModelException(
      'the spend-material request and $pool store must belong to the '
      'wallet account being used for acquisition',
    );
  }
  final storedByKey = {
    for (final note in notes) '${note.tx}:${note.output}': note,
  };
  final spent = {for (final spend in storedSpends) spend.nullifier};
  for (final identity in request.noteIdentities) {
    final stored = storedByKey[identity.key];
    if (stored == null || !identity.matches(stored)) {
      throw ZcashModelException(
        'a requested $pool note identity does not exactly match the '
        'durable note held by this wallet',
      );
    }
    if (spent.contains(identity.nullifier)) {
      throw ZcashModelException(
        'a requested $pool note is already spent in the durable wallet '
        'state',
      );
    }
  }
}

bool _isBuildable(ZcashScannedNote note) => switch (note.pool) {
  'sapling' =>
    SaplingNoteSet.fromScan(notes: [note]).tracked.single.status ==
        SaplingNoteStatus.spendable,
  'orchard' =>
    OrchardNoteSet.fromScan(notes: [note]).tracked.single.status ==
        OrchardNoteStatus.migratable,
  _ =>
    IronwoodNoteSet.fromScan(notes: [note]).tracked.single.status ==
        IronwoodNoteStatus.spendable,
};

List<ZcashScannedNote> _requireExactSelectedNotes(
  ZcashScanResult scanned,
  ZcashSpendMaterialRequest request,
) {
  final pool = request.pool;
  final discoveredByKey = {
    for (final note in scanned.notes) '${note.tx}:${note.output}': note,
  };
  final selected = <ZcashScannedNote>[];
  for (final identity in request.noteIdentities) {
    final note = discoveredByKey[identity.key];
    if (note == null || !identity.matches(note)) {
      throw ZcashModelException(
        'the reacquired $pool note identity does not exactly match the '
        'durable note selected by the wallet',
      );
    }
    if (!_isBuildable(note)) {
      throw ZcashModelException(
        'the reacquired $pool note is missing its witness or note '
        'reconstruction fields and cannot be passed to a transaction build',
      );
    }
    selected.add(note);
  }
  return List.unmodifiable(selected);
}

void _requireStillUnspent(
  ZcashScanResult scanned,
  ZcashSpendMaterialRequest request,
) {
  final selectedNullifiers = {
    for (final identity in request.noteIdentities) identity.nullifier,
  };
  for (final spend in scanned.spends) {
    if (spend.pool == request.pool &&
        selectedNullifiers.contains(spend.nullifier)) {
      throw ZcashModelException(
        'a selected ${request.pool} note was spent in the continuous range '
        'used to acquire its witness',
      );
    }
  }
}

Future<void> _requireUnchangedAnchor({
  required ZcashSpendMaterialSource source,
  required ZcashSpendMaterialRequest request,
  required ZcashLightwalletdScanSource served,
  required TreeState anchorState,
}) async {
  final firstHash = served.lastBlockHash;
  final repeated = await source.fetchRange(
    request.anchorHeight,
    request.anchorHeight,
  );
  final repeatedHash = repeated.lastBlockHash;
  if (repeated.blocks.length != 1 ||
      repeated.heights.single != request.anchorHeight ||
      firstHash == null ||
      repeatedHash == null ||
      repeatedHash != firstHash) {
    throw ZcashChainReorgException(
      height: request.anchorHeight,
      expectedPrevHash: firstHash,
      servedPrevHash: repeatedHash ?? '(missing)',
      message:
          'the anchor block changed while spend material was being acquired; '
          'discarding the witness rather than building on a possible reorg',
    );
  }

  final repeatedState = await source.fetchTreeState(request.anchorHeight);
  final firstStateHash = blockHashFromDisplayedHash(anchorState.hash);
  final repeatedStateHash = blockHashFromDisplayedHash(repeatedState.hash);
  if (repeatedState.height != anchorState.height ||
      repeatedStateHash == null ||
      firstStateHash == null ||
      repeatedStateHash != firstStateHash ||
      ZcashSpendMaterialRequest.shieldedPools.any(
        (pool) =>
            _frontierOf(repeatedState, pool) != _frontierOf(anchorState, pool),
      )) {
    throw ZcashChainReorgException(
      height: request.anchorHeight,
      expectedPrevHash: firstStateHash,
      servedPrevHash: repeatedStateHash ?? '(missing)',
      message:
          'the anchor tree state changed while spend material was being '
          'acquired; discarding the witness rather than building on a '
          'possible reorg',
    );
  }
}

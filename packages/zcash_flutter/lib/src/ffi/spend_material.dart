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

/// A lightwalletd-backed source whose scan is performed by zcash_ffi.
class NativeLightwalletdSpendMaterialSource
    implements ZcashSpendMaterialSource {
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

/// Reacquires witnesses and note reconstruction fields for one build that
/// spends notes of the request's pool.
///
/// The range from the oldest note to the anchor is read [chunkBlocks] at a
/// time, with the witnesses of each piece carried into the next, so that its
/// length is not bounded by memory. [onProgress] is told how many of its
/// blocks have been scanned.
///
/// The material's scan also carries the roots of the other shielded trees at
/// the anchor, as the node's tree state gives them: a transaction that spends
/// from one pool into another names a root of each. Such a root is null when
/// its tree is empty.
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
  _requireWalletSelection(wallet, request);

  final start = request.earliestNoteHeight;
  if (start == 0) {
    throw ZcashModelException(
      'a note at height zero has no preceding tree state from which a '
      'continuous witness scan can begin',
    );
  }
  final wanted = {
    for (final identity in request.noteIdentities) identity.key: identity,
  };
  final watched = ZcashWatchedNullifiers.forPool(
    pool,
    request.noteIdentities.map((identity) => identity.nullifier),
  );
  final total = request.anchorHeight - start + 1;

  var cursor = ZcashLightwalletdSyncCursor.fromTreeState(
    await source.fetchTreeState(start - 1),
  );
  // The witnesses of the selected notes found so far, by note key, rooted at
  // the end of the last piece.
  var witnesses = <String, String>{};
  final found = <String, ZcashScannedNote>{};
  final spends = <ZcashObservedSpend>[];
  final diagnostics = <ZcashScanBlockDiagnostic>[];
  var scannedBlocks = 0;
  late ZcashLightwalletdScanSource served;
  late TreeState anchorState;
  late ZcashScanResult scanned;
  for (var from = start; from <= request.anchorHeight; from += chunkBlocks) {
    final to = from + chunkBlocks - 1 < request.anchorHeight
        ? from + chunkBlocks - 1
        : request.anchorHeight;
    served = await source.fetchRange(from, to);
    final envelope = cursor.scanInputFor(
      served,
      network: source.network,
      includeSaplingWitnesses: pool == 'sapling',
      includeOrchardWitnesses: pool != 'sapling',
      watchedNullifiers: watched,
      trackedWitnesses: ZcashTrackedWitnesses.forPool(pool, witnesses),
    );
    anchorState = await source.fetchTreeState(to);
    cursor = cursor.advance(scanned: served, treeState: anchorState);
    scanned = await source.scan(envelope);

    final range = scanned.scannedHeightRange;
    if (range == null ||
        range.start != from ||
        range.end != to ||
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
    if (advanced.length != witnesses.length ||
        witnesses.keys.any((key) => !advanced.containsKey(key))) {
      throw ZcashModelException(
        'the native scan did not advance the witnesses it was given, so the '
        'witnesses of the earlier blocks cannot be carried to the anchor',
      );
    }
    witnesses = {...advanced};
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
      witnesses[key] = witness;
    }
    spends.addAll(scanned.spends);
    diagnostics.addAll(scanned.diagnostics);
    scannedBlocks += scanned.scannedBlocks;
    onProgress?.call(to - start + 1, total);
  }

  final whole = ZcashScanResult(
    scannedBlocks: scannedBlocks,
    discoveredNotes: found.length,
    totalValue: found.values.fold(0, (sum, note) => sum + note.value),
    notes: [
      for (final entry in found.entries)
        _withWitness(entry.value, witnesses[entry.key]!),
    ],
    spends: spends,
    scannedHeightRange: CompactBlockScanRange(
      start: start,
      end: request.anchorHeight,
    ),
    orderedBlocks: scannedBlocks,
    diagnostics: diagnostics,
    orchardActions: scanned.orchardActions,
    saplingAnchor: scanned.saplingAnchor,
    orchardAnchor: scanned.orchardAnchor,
    ironwoodAnchor: scanned.ironwoodAnchor,
  );

  final boundary = await _requireExactAnchor(
    source: source,
    pool: pool,
    scanned: whole,
    anchorState: anchorState,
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
    saplingAnchor: whole.saplingAnchor ?? boundary.saplingAnchor,
    orchardAnchor: whole.orchardAnchor ?? boundary.orchardAnchor,
    ironwoodAnchor: whole.ironwoodAnchor ?? boundary.ironwoodAnchor,
  );
  return ZcashSpendMaterial.verified(
    accountFingerprint: request.accountFingerprint,
    pool: pool,
    anchorHeight: request.anchorHeight,
    anchorBlockHash: served.lastBlockHash!,
    scan: buildScan,
  );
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
Future<ZcashScanResult> _requireExactAnchor({
  required ZcashSpendMaterialSource source,
  required String pool,
  required ZcashScanResult scanned,
  required TreeState anchorState,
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
      blocks: const [],
    ),
  );
  final root = ZcashSpendMaterial.anchorOf(boundary, pool);
  if (boundary.scannedBlocks != 0 ||
      root == null ||
      root != ZcashSpendMaterial.anchorOf(scanned, pool)) {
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

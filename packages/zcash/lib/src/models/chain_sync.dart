import 'chain_reorg.dart';
import 'lightwalletd_scan_source.dart';
import 'note_store.dart';
import 'scan.dart';
import 'spend.dart';
import 'tree_state.dart';

sealed class ZcashSyncOutcome {
  const ZcashSyncOutcome();
}

class ZcashSyncAdvanced extends ZcashSyncOutcome {
  final CompactBlockScanRange range;

  final ZcashScanResult scan;

  final ZcashLightwalletdSyncCursor cursor;

  const ZcashSyncAdvanced({
    required this.range,
    required this.scan,
    required this.cursor,
  });
}

class ZcashSyncCaughtUp extends ZcashSyncOutcome {
  final int chainHeight;

  const ZcashSyncCaughtUp({required this.chainHeight});
}

class ZcashSyncReorged extends ZcashSyncOutcome {
  final ZcashReorgRecovery recovery;

  final ZcashChainReorgException detection;

  const ZcashSyncReorged({required this.recovery, required this.detection});
}

/// Lets a sync carry witnesses through the blocks it scans, so that they
/// need not be read again for them. See [ZcashWalletSyncState.syncThrough].
abstract interface class ZcashSyncWitnessing {
  /// Readies the witnesses to be carried from [cursor] on a chain whose tip
  /// is [tip], and returns the last height they can be carried to, or null
  /// when they will not be carried from there.
  Future<int?> carryThrough(
    ZcashLightwalletdSyncCursor cursor, {
    required int tip,
  });

  /// The witnesses to carry through the blocks from [cursor] to [end] of a
  /// chain whose tip is [tip], by `tx:output`, or null to scan them without.
  Map<String, String>? trackedFor(
    ZcashLightwalletdSyncCursor cursor, {
    required int end,
    required int tip,
  });

  /// Takes what the scan of [start]-[end] that carried [tracked] made, once
  /// the stores have it. [next] is the sync's position after it.
  void advanced(
    ZcashScanResult result, {
    required int start,
    required int end,
    required Map<String, String> tracked,
    required ZcashLightwalletdSyncCursor next,
  });

  /// The scan refused the witnesses it was given.
  void refused();
}

class ZcashChainSync {
  ZcashChainSync({
    required ZcashLightwalletdSyncCursor cursor,
    required this.accountFingerprint,
    required this.chainTip,
    required this.fetchRange,
    required this.fetchTreeState,
    required this.scan,
    required this.servedBlockHashAt,
    this.saplingStore,
    this.orchardStore,
    this.ironwoodStore,
    this.network,
    this.includeSaplingWitnesses = false,
    this.includeOrchardWitnesses = false,
    this.rangeSize = 100,
    this.witnessing,
  }) : _cursor = cursor {
    if (saplingStore == null && orchardStore == null && ironwoodStore == null) {
      throw ZcashModelException(
        'a sync with no note store advances a cursor and remembers nothing: '
        'the notes it discovers are dropped, and the spends it would have '
        'watched for can never be watched, because a watch set is built out of '
        'notes a store already holds.',
      );
    }
    if (rangeSize < 1) {
      throw ZcashModelException('a sync range covers at least one block');
    }
  }

  final Future<int> Function() chainTip;

  final Future<ZcashLightwalletdScanSource> Function(int start, int end)
  fetchRange;

  final Future<TreeState> Function(int height) fetchTreeState;

  final Future<ZcashScanResult> Function(ScanInputEnvelope envelope) scan;

  final Future<String?> Function(int height) servedBlockHashAt;

  final String accountFingerprint;

  final SaplingNoteStore? saplingStore;
  final OrchardNoteStore? orchardStore;
  final IronwoodNoteStore? ironwoodStore;

  final String? network;

  final bool includeSaplingWitnesses;
  final bool includeOrchardWitnesses;

  final int rangeSize;

  /// Carries the witnesses of the Ironwood notes through the blocks, when
  /// the sync asks for no Orchard witnesses of its own.
  final ZcashSyncWitnessing? witnessing;

  ZcashLightwalletdSyncCursor _cursor;
  bool _stepping = false;

  ZcashLightwalletdSyncCursor get cursor => _cursor;

  ZcashChainTrail get trail => _cursor.trail;

  ZcashWatchedNullifiers get watchSet => ZcashWatchedNullifiers(
    sapling: saplingStore?.nullifiersToWatch ?? const [],
    orchard: orchardStore?.nullifiersToWatch ?? const [],
    ironwood: ironwoodStore?.nullifiersToWatch ?? const [],
  );

  Future<ZcashSyncOutcome> step() async {
    if (_stepping) {
      throw ZcashModelException(
        'this sync is already advancing a range. Two steps in flight over one '
        'cursor would scan the same range twice, or apply a scan the cursor '
        'has already moved past — the order broken in the one way an object '
        'cannot see afterwards.',
      );
    }
    _stepping = true;
    try {
      return await _step();
    } finally {
      _stepping = false;
    }
  }

  Future<ZcashSyncOutcome> _step() async {
    final tip = await chainTip();
    final start = _cursor.nextHeight;
    if (tip < start) {
      return ZcashSyncCaughtUp(chainHeight: tip);
    }
    var end = tip < start + rangeSize - 1 ? tip : start + rangeSize - 1;
    final witnessing = includeOrchardWitnesses ? null : this.witnessing;
    // A range that would carry the witnesses past where they can go ends
    // there, and the rest of it is the next range.
    final carried = await witnessing?.carryThrough(_cursor, tip: tip);
    if (carried != null && carried >= start && carried < end) end = carried;

    final source = await fetchRange(start, end);

    var tracked = witnessing?.trackedFor(_cursor, end: end, tip: tip);
    ScanInputEnvelope envelopeFor(Map<String, String>? tracked) =>
        _cursor.scanInputFor(
          source,
          network: network,
          includeSaplingWitnesses: includeSaplingWitnesses,
          includeOrchardWitnesses: includeOrchardWitnesses || tracked != null,
          watchedNullifiers: watchSet,
          trackedWitnesses: tracked == null || tracked.isEmpty
              ? null
              : ZcashTrackedWitnesses(ironwood: tracked),
        );

    ScanInputEnvelope envelope;
    final ZcashLightwalletdSyncCursor next;
    try {
      envelope = envelopeFor(tracked);
      next = _cursor.advance(
        scanned: source,
        treeState: await fetchTreeState(end),
      );
    } on ZcashChainReorgException catch (detection) {
      return ZcashSyncReorged(
        detection: detection,
        recovery: await ZcashReorgRecovery.find(
          trail: _cursor.trail,
          servedBlockHashAt: servedBlockHashAt,
        ),
      );
    }

    ZcashScanResult result;
    try {
      result = await scan(envelope);
    } catch (_) {
      // The scan checks a carried witness against the tree it continues
      // from, and makes the witnesses as it goes. A scan that fails with
      // them is run again without, as the blocks were scanned before they
      // were carried: an error of its own fails the sync then.
      if (tracked == null) rethrow;
      witnessing!.refused();
      tracked = null;
      envelope = envelopeFor(null);
      result = await scan(envelope);
    }
    final scanned = result.scannedHeightRange;
    if (scanned == null || scanned.start != start || scanned.end != end) {
      throw ZcashModelException(
        'this sync checked and requested heights $start-$end and the scan '
        'reports '
        '${scanned == null ? 'no range at all' : '${scanned.start}-${scanned.end}'}. '
        'Applying it would leave the stores claiming coverage of blocks that '
        'were never read and move the cursor past them.',
      );
    }

    final canonicalResult = _withCanonicalBlockHashes(result, source);
    // The stores get what a scan without witnesses gives: the witnesses
    // carried for them are taken on their own.
    final stored = tracked == null
        ? canonicalResult
        : _withoutOrchardWitnesses(canonicalResult);

    saplingStore?.apply(stored, accountFingerprint: accountFingerprint);
    orchardStore?.apply(stored, accountFingerprint: accountFingerprint);
    ironwoodStore?.apply(stored, accountFingerprint: accountFingerprint);

    _cursor = next;
    if (tracked != null) {
      witnessing!.advanced(
        canonicalResult,
        start: start,
        end: end,
        tracked: tracked,
        next: next,
      );
    }
    return ZcashSyncAdvanced(
      range: CompactBlockScanRange(start: start, end: end),
      scan: canonicalResult,
      cursor: next,
    );
  }

  /// [result] as a scan asked for no Orchard or Ironwood witnesses gives
  /// it: without them, and without what those notes are rebuilt from.
  static ZcashScanResult _withoutOrchardWitnesses(ZcashScanResult result) =>
      ZcashScanResult(
        scannedBlocks: result.scannedBlocks,
        discoveredNotes: result.discoveredNotes,
        totalValue: result.totalValue,
        notes: [
          for (final note in result.notes)
            if (note.pool != 'orchard' && note.pool != 'ironwood')
              note
            else
              ZcashScannedNote(
                height: note.height,
                tx: note.tx,
                output: note.output,
                value: note.value,
                pool: note.pool,
                nullifier: note.nullifier,
                commitmentPosition: note.commitmentPosition,
                isChange: note.isChange,
                blockHash: note.blockHash,
              ),
        ],
        spends: result.spends,
        scannedHeightRange: result.scannedHeightRange,
        orderedBlocks: result.orderedBlocks,
        diagnostics: result.diagnostics,
        orchardActions: result.orchardActions,
        saplingAnchor: result.saplingAnchor,
      );

  ZcashScanResult _withCanonicalBlockHashes(
    ZcashScanResult result,
    ZcashLightwalletdScanSource source,
  ) {
    String hashAt(int height, String scannerHash) {
      final servedHash = source.blockHashAt(height);
      if (servedHash == null || servedHash.length != 64) {
        throw ZcashModelException(
          'the compact-block source did not provide a 32-byte canonical hash '
          'for a wallet event at height $height',
        );
      }
      if (scannerHash.isNotEmpty && scannerHash != servedHash) {
        throw ZcashModelException(
          'the scanner and compact-block source disagree on the canonical '
          'block at height $height',
        );
      }
      return servedHash;
    }

    return ZcashScanResult(
      scannedBlocks: result.scannedBlocks,
      discoveredNotes: result.discoveredNotes,
      totalValue: result.totalValue,
      notes: [
        for (final note in result.notes)
          ZcashScannedNote(
            height: note.height,
            tx: note.tx,
            output: note.output,
            value: note.value,
            pool: note.pool,
            nullifier: note.nullifier,
            commitmentPosition: note.commitmentPosition,
            isChange: note.isChange,
            witness: note.witness,
            recipient: note.recipient,
            rseed: note.rseed,
            rcm: note.rcm,
            rho: note.rho,
            noteVersion: note.noteVersion,
            blockHash: hashAt(note.height, note.blockHash ?? ''),
          ),
      ],
      spends: [
        for (final spend in result.spends)
          ZcashObservedSpend(
            height: spend.height,
            tx: spend.tx,
            pool: spend.pool,
            nullifier: spend.nullifier,
            index: spend.index,
            noteIndex: spend.noteIndex,
            blockHash: hashAt(spend.height, spend.blockHash ?? ''),
          ),
      ],
      scannedHeightRange: result.scannedHeightRange,
      orderedBlocks: result.orderedBlocks,
      diagnostics: result.diagnostics,
      orchardActions: result.orchardActions,
      saplingAnchor: result.saplingAnchor,
      orchardAnchor: result.orchardAnchor,
      ironwoodAnchor: result.ironwoodAnchor,
      advancedWitnesses: result.advancedWitnesses,
    );
  }

  Future<ZcashSyncOutcome> syncToTip({
    void Function(ZcashSyncAdvanced advanced)? onAdvanced,
  }) async {
    while (true) {
      final outcome = await step();
      if (outcome is! ZcashSyncAdvanced) return outcome;
      onAdvanced?.call(outcome);
    }
  }

  void resumeFrom({
    required ZcashReorgRecovery recovery,
    required TreeState treeState,
  }) {
    for (final entry in {
      'Sapling': saplingStore?.coveredThrough,
      'Orchard': orchardStore?.coveredThrough,
      'Ironwood': ironwoodStore?.coveredThrough,
    }.entries) {
      final through = entry.value;
      if (through == null || through <= recovery.forkHeight) continue;
      throw ZcashModelException(
        'the ${entry.key} store still covers through height $through and the '
        'chains parted after ${recovery.forkHeight}. Call '
        'rollbackTo(${recovery.forkHeight}) on it first: a reorg is not a '
        'spend, so nothing in a later scan removes the notes the abandoned '
        'chain paid, and resuming over them counts money that no longer exists '
        'beside the money that replaced it. This sync will not do it for you — '
        'a store is rolled back on instruction.',
      );
    }

    _cursor = ZcashLightwalletdSyncCursor.resumingAfterReorg(
      recovery: recovery,
      treeState: treeState,
      trail: _cursor.trail,
    );
  }
}

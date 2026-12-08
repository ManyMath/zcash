import 'account_balance.dart';
import 'address.dart';
import 'chain_reorg.dart';
import 'chain_sync.dart';
import 'ironwood_pending_send.dart';
import 'lightwalletd_scan_source.dart';
import 'note_store.dart';
import 'scan.dart';
import 'spend.dart';
import 'transaction_history.dart';
import 'transparent_coins.dart';
import 'transparent_state.dart';
import 'tree_state.dart';

class ZcashWalletSyncState {
  ZcashWalletSyncState({
    required ZcashLightwalletdSyncCursor cursor,
    required this.network,
    required this.accountFingerprint,
    required this.sapling,
    required this.orchard,
    required this.ironwood,
    ZcashTransparentState? transparent,
    IronwoodPendingSendState? pendingIronwoodSends,
    ZcashLightwalletdSyncCursor? witnessCursor,
  }) : transparent =
           transparent ??
           ZcashTransparentState.empty(
             network: network,
             accountFingerprint: accountFingerprint,
           ),
       pendingIronwoodSends =
           pendingIronwoodSends ?? IronwoodPendingSendState(),
       _cursor = cursor,
       // Witnesses from above the wallet's position are from a state that
       // was not written down together with it.
       _witnessCursor =
           witnessCursor != null &&
               witnessCursor.nextHeight <= cursor.nextHeight
           ? witnessCursor
           : null {
    // The witnesses go with the position they were rooted at.
    if (witnessCursor != null && _witnessCursor == null) {
      ironwood.replaceWitnesses(const {});
    }
    _checkPositions();
  }

  factory ZcashWalletSyncState.atBirthday({
    required ZcashLightwalletdSyncCursor cursor,
    required ZcashAddressNetwork network,
    required String accountFingerprint,
    ZcashTransparentState? transparent,
  }) => ZcashWalletSyncState(
    cursor: cursor,
    network: network,
    accountFingerprint: accountFingerprint,
    sapling: SaplingNoteStore(),
    orchard: OrchardNoteStore(),
    ironwood: IronwoodNoteStore(),
    transparent: transparent,
  );

  static const int version = 3;

  final ZcashAddressNetwork network;

  final String accountFingerprint;

  final SaplingNoteStore sapling;
  final OrchardNoteStore orchard;
  final IronwoodNoteStore ironwood;
  final ZcashTransparentState transparent;
  final IronwoodPendingSendState pendingIronwoodSends;

  ZcashLightwalletdSyncCursor _cursor;
  ZcashChainSync? _sync;

  /// Where the witnesses of the Ironwood notes are rooted, when they are
  /// kept. See [keepIronwoodWitnesses].
  ZcashLightwalletdSyncCursor? _witnessCursor;
  bool _keeping = false;

  /// How far below the wallet's position [keepIronwoodWitnesses] roots the
  /// witnesses by default: the depth of the anchor a spend is built on.
  static const defaultWitnessDepth = 3;

  /// The height of the block whose tree the kept Ironwood witnesses are
  /// rooted at, or null when none are kept.
  int? get witnessedThrough {
    final position = _witnessCursor;
    return position == null ? null : position.nextHeight - 1;
  }

  /// The hash of the block at [witnessedThrough].
  String? get witnessedBlockHash => _witnessCursor?.priorBlockHash;

  /// Drops the kept witnesses. The next [keepIronwoodWitnesses] makes them
  /// again from the earliest unspent note.
  void forgetIronwoodWitnesses() {
    _witnessCursor = null;
    ironwood.replaceWitnesses(const {});
  }

  /// Brings the witnesses of the unspent Ironwood notes to the tree [depth]
  /// blocks below the wallet's position, and keeps them in the note store,
  /// with what each note is rebuilt from for a spend.
  ///
  /// A spend anchored at [witnessedThrough] then needs no block: its
  /// witnesses are here, and are only checked against the node's tree. To
  /// run after the wallet's sync has caught up, and not during one.
  ///
  /// The blocks since the last call are read again, [rangeSize] at a time,
  /// with the witnesses carried from one piece into the next. The first
  /// call, and a call after the witnesses were dropped, reads from the
  /// earliest unspent note. [onAdvanced] is called after each piece, when
  /// the store and the position agree and can be written down, and
  /// [onProgress] with the blocks read of those to read.
  ///
  /// The witnesses are dropped when the chain no longer continues from
  /// where they are rooted, and when the scan refuses them: the next call
  /// starts over. A failure to reach the server leaves them as they were.
  Future<void> keepIronwoodWitnesses({
    required Future<ZcashLightwalletdScanSource> Function(int start, int end)
    fetchRange,
    required Future<TreeState> Function(int height) fetchTreeState,
    required Future<ZcashScanResult> Function(ScanInputEnvelope envelope) scan,
    int depth = defaultWitnessDepth,
    int rangeSize = 1000,
    Future<void> Function()? onAdvanced,
    void Function(int scannedBlocks, int totalBlocks)? onProgress,
  }) async {
    if (depth < 0 || rangeSize < 1) {
      throw ZcashModelException(
        'witnesses are kept at or below the wallet position, a piece of at '
        'least one block at a time',
      );
    }
    if (_keeping) {
      throw ZcashModelException(
        'the witnesses of this wallet are already being advanced',
      );
    }
    _keeping = true;
    try {
      await _keepIronwoodWitnesses(
        fetchRange: fetchRange,
        fetchTreeState: fetchTreeState,
        scan: scan,
        depth: depth,
        rangeSize: rangeSize,
        onAdvanced: onAdvanced,
        onProgress: onProgress,
      );
    } finally {
      _keeping = false;
    }
  }

  Future<void> _keepIronwoodWitnesses({
    required Future<ZcashLightwalletdScanSource> Function(int start, int end)
    fetchRange,
    required Future<TreeState> Function(int height) fetchTreeState,
    required Future<ZcashScanResult> Function(ScanInputEnvelope envelope) scan,
    required int depth,
    required int rangeSize,
    Future<void> Function()? onAdvanced,
    void Function(int scannedBlocks, int totalBlocks)? onProgress,
  }) async {
    final target = cursor.nextHeight - 1 - depth;
    const key = _noteKey;
    final unspent = _unspentIronwood;

    final wanted = [
      for (final note in unspent())
        if (note.height <= target) note,
    ];
    if (wanted.isEmpty) {
      forgetIronwoodWitnesses();
      return;
    }
    final earliest = wanted
        .map((note) => note.height)
        .reduce((a, b) => a < b ? a : b);

    var position = _witnessCursor;
    final through = witnessedThrough;
    // A sync that read a lower tip than the one before, from a server
    // behind the last, ends a few blocks short of where the witnesses are.
    // They stay for the next refresh when the block they end on is still
    // the server's.
    if (position != null &&
        through != null &&
        through > target &&
        through <= target + depth) {
      String? served;
      try {
        served = (await fetchRange(through, through)).blockHashAt(through);
      } catch (_) {
        served = null;
      }
      if (served != null && served == position.priorBlockHash) return;
    }
    if (position == null ||
        through == null ||
        // The chain is shorter than it was.
        through > target ||
        // Every note that was witnessed is spent: the blocks up to the
        // next one need not be read.
        through < earliest - 1 ||
        wanted.any((note) => note.height <= through && note.witness == null)) {
      forgetIronwoodWitnesses();
      position = ZcashLightwalletdSyncCursor.fromTreeState(
        await fetchTreeState(earliest - 1),
      );
      _witnessCursor = position;
    }

    final first = position.nextHeight;
    final total = target - first + 1;
    while (position!.nextHeight <= target) {
      final from = position.nextHeight;
      final to = from + rangeSize - 1 < target ? from + rangeSize - 1 : target;
      final served = await fetchRange(from, to);
      final tracked = {
        for (final note in unspent())
          if (note.witness != null) key(note): note.witness!,
      };
      final ScanInputEnvelope envelope;
      final ZcashLightwalletdSyncCursor next;
      try {
        envelope = position.scanInputFor(
          served,
          network: switch (network) {
            ZcashAddressNetwork.mainnet => 'main',
            ZcashAddressNetwork.testnet => 'test',
            ZcashAddressNetwork.regtest => 'regtest',
          },
          includeOrchardWitnesses: true,
          trackedWitnesses: ZcashTrackedWitnesses(ironwood: tracked),
        );
        next = position.advance(
          scanned: served,
          treeState: await fetchTreeState(to),
        );
      } on ZcashChainReorgException {
        // The sync finds the fork and rolls the stores back. What was
        // witnessed is on the other chain.
        forgetIronwoodWitnesses();
        return;
      }

      final ZcashScanResult result;
      try {
        result = await scan(envelope);
      } catch (error) {
        // The scan checks a witness against the tree it continues from.
        if ('$error'.contains('tracked witness') ||
            '$error'.contains('tracked_witness')) {
          forgetIronwoodWitnesses();
        }
        rethrow;
      }
      _takeWitnesses(result, from: from, to: to, tracked: tracked);
      _witnessCursor = position = next;
      onProgress?.call(to - first + 1, total);
      await onAdvanced?.call();
    }
  }

  static String _noteKey(ZcashScannedNote note) => '${note.tx}:${note.output}';

  /// The Ironwood notes a spend can use: the unspent ones, whose spends the
  /// sync can see.
  List<ZcashScannedNote> _unspentIronwood() {
    final spent = {for (final spend in ironwood.spends) spend.nullifier};
    return [
      for (final note in ironwood.notes)
        if (note.nullifier != null &&
            note.commitmentPosition != null &&
            note.height > 0 &&
            !spent.contains(note.nullifier))
          note,
    ];
  }

  /// Takes what a scan of [from]-[to] that carried [tracked] made: the
  /// witnesses it advanced, those of the notes it found, and what those
  /// notes are rebuilt from for a spend. A scan that did not do all of that
  /// drops the witnesses and throws.
  void _takeWitnesses(
    ZcashScanResult result, {
    required int from,
    required int to,
    required Map<String, String> tracked,
  }) {
    const key = _noteKey;
    final unspent = _unspentIronwood;
    final range = result.scannedHeightRange;
    final advanced =
        result.advancedWitnesses?.ironwood ?? const <String, String>{};
    if (range == null ||
        range.start != from ||
        range.end != to ||
        advanced.length != tracked.length ||
        tracked.keys.any((id) => !advanced.containsKey(id))) {
      forgetIronwoodWitnesses();
      throw ZcashModelException(
        'the scan of blocks $from-$to did not report that range, or did not '
        'advance the witnesses it was given',
      );
    }
    final witnesses = {
      ...advanced,
      for (final note in result.notes)
        if (note.pool == 'ironwood' && note.witness != null)
          key(note): note.witness!,
    };
    // A scan reports what a note is rebuilt from for a spend, its
    // recipient and its randomness, only when it is asked for witnesses:
    // the wallet's notes get them here.
    final held = {for (final note in unspent()) key(note): note};
    final rebuilt = <ZcashScannedNote>[];
    for (final note in result.notes) {
      final known = held[key(note)];
      if (note.pool != 'ironwood' || known == null) continue;
      if (note.height != known.height ||
          note.value != known.value ||
          note.nullifier != known.nullifier ||
          note.commitmentPosition != known.commitmentPosition) {
        forgetIronwoodWitnesses();
        throw ZcashModelException(
          'the scan of blocks $from-$to found the note at height '
          '${known.height} with another value, nullifier or position than '
          'the wallet holds for it',
        );
      }
      rebuilt.add(
        ZcashScannedNote(
          height: known.height,
          tx: known.tx,
          output: known.output,
          value: known.value,
          pool: known.pool,
          recipient: note.recipient,
          rseed: note.rseed,
          rcm: note.rcm,
          rho: note.rho,
          noteVersion: note.noteVersion,
        ),
      );
    }
    if (rebuilt.isNotEmpty) {
      ironwood.apply(
        ZcashScanResult(
          scannedBlocks: to - from + 1,
          discoveredNotes: rebuilt.length,
          totalValue: rebuilt.fold(0, (sum, note) => sum + note.value),
          notes: rebuilt,
          scannedHeightRange: CompactBlockScanRange(start: from, end: to),
        ),
        accountFingerprint: accountFingerprint,
      );
    }
    final kept = <String, String>{};
    for (final note in unspent()) {
      final witness = witnesses[key(note)];
      if (witness != null) {
        kept[key(note)] = witness;
      } else if (note.height <= to) {
        forgetIronwoodWitnesses();
        throw ZcashModelException(
          'the scan of blocks $from-$to has no witness for a note the '
          'wallet holds at height ${note.height}',
        );
      }
    }
    ironwood.replaceWitnesses(kept);
  }

  ZcashLightwalletdSyncCursor get cursor => _sync?.cursor ?? _cursor;

  ZcashAccountBalance balance({TransparentCoinSet? transparent}) =>
      ZcashAccountBalance.fromStores(
        sapling: sapling,
        orchard: orchard,
        ironwood: ironwood,
        transparent: transparent ?? this.transparent.coinSet,
      );

  ZcashTransactionHistory history() => ZcashTransactionHistory.fromStores(
    sapling: sapling,
    orchard: orchard,
    ironwood: ironwood,
    transparent: transparent,
  );

  /// A sync over this wallet's stores. With [witnessDepth], it carries the
  /// witnesses of the Ironwood notes through the blocks it scans up to
  /// [witnessDepth] below the tip, while they are rooted where it is, so
  /// that [keepIronwoodWitnesses] reads only the blocks after those. A
  /// wallet restored from before Ironwood starts them where Ironwood does,
  /// and has its blocks read once.
  ZcashChainSync syncThrough({
    required Future<int> Function() chainTip,
    required Future<ZcashLightwalletdScanSource> Function(int start, int end)
    fetchRange,
    required Future<TreeState> Function(int height) fetchTreeState,
    required Future<ZcashScanResult> Function(ScanInputEnvelope envelope) scan,
    required Future<String?> Function(int height) servedBlockHashAt,
    String? network,
    bool includeSaplingWitnesses = false,
    bool includeOrchardWitnesses = false,
    int rangeSize = 100,
    int? witnessDepth,
  }) {
    if (witnessDepth != null && witnessDepth < 0) {
      throw ZcashModelException('witnesses are kept at or below the tip');
    }
    if (_sync != null) {
      throw ZcashModelException(
        'this wallet already has a sync. Two syncs over one set of stores '
        'would scan a range twice or apply one the other has moved past, and '
        'neither is visible afterwards — a note merged twice looks exactly '
        'like a note merged once. Keep the sync this returned; a reorg is '
        'resumed on it with resumeFrom rather than by making another.',
      );
    }
    final expectedNetwork = switch (this.network) {
      ZcashAddressNetwork.mainnet => 'main',
      ZcashAddressNetwork.testnet => 'test',
      ZcashAddressNetwork.regtest => 'regtest',
    };
    if (network != null) {
      final ZcashAddressNetwork requested;
      try {
        requested = ZcashAddressNetwork.fromJson(network);
      } on FormatException {
        throw ZcashModelException('the requested scan network is unknown');
      }
      if (requested != this.network) {
        throw ZcashModelException(
          'this wallet is bound to ${this.network.name}; it cannot scan the '
          '$network network into the same persisted state',
        );
      }
    }
    return _sync = ZcashChainSync(
      cursor: _cursor,
      accountFingerprint: accountFingerprint,
      saplingStore: sapling,
      orchardStore: orchard,
      ironwoodStore: ironwood,
      chainTip: chainTip,
      fetchRange: fetchRange,
      fetchTreeState: fetchTreeState,
      scan: scan,
      servedBlockHashAt: servedBlockHashAt,
      network: expectedNetwork,
      includeSaplingWitnesses: includeSaplingWitnesses,
      includeOrchardWitnesses: includeOrchardWitnesses,
      rangeSize: rangeSize,
      witnessing: witnessDepth == null
          ? null
          : _SyncWitnessing(
              this,
              witnessDepth,
              fetchRange: fetchRange,
              fetchTreeState: fetchTreeState,
              scan: scan,
            ),
    );
  }

  Map<String, Object?> toJson() {
    _checkPositions();
    return {
      'wallet_sync_version': version,
      'network': network.name,
      'account_fingerprint': accountFingerprint,
      'cursor': cursor.toJson(),
      'sapling': sapling.toJson(),
      'orchard': orchard.toJson(),
      'ironwood': ironwood.toJson(),
      'transparent': transparent.toJson(),
      'pending_ironwood_sends': pendingIronwoodSends.toJson(),
      if (_witnessCursor != null) 'witness_cursor': _witnessCursor!.toJson(),
    };
  }

  factory ZcashWalletSyncState.fromJson(Map<String, Object?> json) {
    final documentVersion = json['wallet_sync_version'];
    if (documentVersion != 2 && documentVersion != version) {
      throw ZcashModelException(
        'wallet_sync_version ${documentVersion ?? '(absent)'} is not 2 or '
        '$version. '
        'A wallet restored from a schema this build only half understands '
        'answers a balance, and a balance is exactly the thing nobody '
        're-checks.',
      );
    }
    final fingerprint = json['account_fingerprint'];
    if (fingerprint is! String) {
      throw ZcashModelException(
        'a wallet document names the account it belongs to: without it the '
        'three stores have nothing to be checked against each other, and the '
        'next scan would set it from whichever account happened to be scanned.',
      );
    }
    final networkValue = json['network'];
    if (networkValue is! String) {
      throw ZcashModelException(
        'a wallet document must name its Zcash network; inferring one would '
        'allow the same account state to be opened against another chain',
      );
    }
    final ZcashAddressNetwork network;
    try {
      network = ZcashAddressNetwork.fromJson(networkValue);
    } on FormatException {
      throw ZcashModelException('the wallet document names an unknown network');
    }
    return ZcashWalletSyncState(
      cursor: ZcashLightwalletdSyncCursor.fromJson(_object(json, 'cursor')),
      network: network,
      accountFingerprint: fingerprint,
      sapling: SaplingNoteStore.fromJson(_object(json, 'sapling')),
      orchard: OrchardNoteStore.fromJson(_object(json, 'orchard')),
      ironwood: IronwoodNoteStore.fromJson(_object(json, 'ironwood')),
      transparent: documentVersion == 2
          ? ZcashTransparentState.empty(
              network: network,
              accountFingerprint: fingerprint,
            )
          : ZcashTransparentState.fromJson(_object(json, 'transparent')),
      pendingIronwoodSends: json['pending_ironwood_sends'] == null
          ? IronwoodPendingSendState()
          : IronwoodPendingSendState.fromJson(
              _object(json, 'pending_ironwood_sends'),
            ),
      witnessCursor: json['witness_cursor'] == null
          ? null
          : ZcashLightwalletdSyncCursor.fromJson(
              _object(json, 'witness_cursor'),
            ),
    );
  }

  void _checkPositions() {
    final frontierHeight = cursor.nextHeight - 1;
    final covered = <String, int?>{
      'Sapling': sapling.coveredThrough,
      'Orchard': orchard.coveredThrough,
      'Ironwood': ironwood.coveredThrough,
    };
    final begun = <String, int?>{
      'Sapling': sapling.coveredFrom,
      'Orchard': orchard.coveredFrom,
      'Ironwood': ironwood.coveredFrom,
    };

    final positions = covered.values.toSet();
    if (positions.length > 1) {
      throw ZcashModelException(
        'these three stores have read the chain to different heights '
        '(${covered.entries.map((e) => '${e.key} ${e.value ?? 'nothing'}').join(', ')}). '
        'A sync applies every range to all three, whether or not the range held '
        'a note of that pool, so one wallet\'s stores share a position. A set '
        'that does not answers a balance which is a whole pool short of the '
        'chain, and says nothing about it until the pool that is behind refuses '
        'a scan. An empty store beside a covered one is the same problem and '
        'not a lesser one — that pool has never been read at all, which a '
        'rescan fixes and a restore does not.',
      );
    }

    if (begun.values.toSet().length > 1) {
      throw ZcashModelException(
        'these three stores begin at different heights '
        '(${begun.entries.map((e) => '${e.key} ${e.value ?? 'nothing'}').join(', ')}). '
        'They end together, so the one that begins latest has a range of chain '
        'below it that nobody read for that pool, and its balance is short by '
        'whatever was in it. Nothing later closes that: a store\'s coverage '
        'only refuses a gap it can see between its own two ends.',
      );
    }

    final through = positions.single;
    if (through != null && through != frontierHeight) {
      throw ZcashModelException(
        'these stores cover through height $through and this wallet\'s '
        'position was taken at height $frontierHeight. '
        '${through < frontierHeight ? 'The stores are behind the cursor: the next scan begins at ${cursor.nextHeight}, so blocks ${through + 1}-$frontierHeight would sit inside their coverage having been read by nobody, and every step from here refuses with a gap the loop cannot fetch — a cursor does not go backwards.' : 'The stores are ahead of the cursor: they hold notes from blocks this position never accepted, and nothing in a later scan removes them.'} '
        'The cursor and the stores were written down at different moments; '
        'restore the set that was written together, or rescan from the earlier '
        'position.',
      );
    }

    for (final entry in <String, String?>{
      'Sapling': sapling.accountFingerprint,
      'Orchard': orchard.accountFingerprint,
      'Ironwood': ironwood.accountFingerprint,
    }.entries) {
      final held = entry.value;
      if (held == null || held == accountFingerprint) continue;
      throw ZcashModelException(
        'the ${entry.key} store has been accumulating a different account than '
        'this wallet names',
      );
    }
    if (transparent.network != network) {
      throw ZcashModelException(
        'the transparent state belongs to ${transparent.network.name}, not '
        'this wallet\'s ${network.name} network',
      );
    }
    if (transparent.accountFingerprint != accountFingerprint) {
      throw const ZcashModelException(
        'the transparent state has been accumulating a different account than '
        'this wallet names',
      );
    }
  }
}

Map<String, Object?> _object(Map<String, Object?> json, String field) {
  final value = json[field];
  if (value is Map<String, Object?>) return value;
  if (value is Map) return value.cast<String, Object?>();
  throw ZcashModelException('"$field" must be an object');
}

/// Carries the witnesses of [state]'s Ironwood notes through a sync of it.
final class _SyncWitnessing implements ZcashSyncWitnessing {
  _SyncWitnessing(
    this.state,
    this.depth, {
    required this.fetchRange,
    required this.fetchTreeState,
    required this.scan,
  });

  final ZcashWalletSyncState state;
  final int depth;
  final Future<ZcashLightwalletdScanSource> Function(int start, int end)
  fetchRange;
  final Future<TreeState> Function(int height) fetchTreeState;
  final Future<ZcashScanResult> Function(ScanInputEnvelope envelope) scan;

  @override
  Future<int?> carryThrough(
    ZcashLightwalletdSyncCursor cursor, {
    required int tip,
  }) async {
    if (state._keeping || cursor.priorIronwoodFrontier == null) return null;
    final position = state._witnessCursor;
    final unspent = state._unspentIronwood();
    if (position == null) return unspent.isEmpty ? tip - depth : null;
    final gap = cursor.nextHeight - position.nextHeight;
    // A wallet that kept them at the anchor of its last refresh has them
    // [depth] blocks behind where its sync goes on. When the anchor after
    // this sync is past that, they are brought there first: those few
    // blocks are read again, and the sync carries them on.
    if (gap > 0 &&
        gap <= depth &&
        tip - depth >= cursor.nextHeight - 1 &&
        unspent.every((note) => note.witness != null)) {
      try {
        await state.keepIronwoodWitnesses(
          fetchRange: fetchRange,
          fetchTreeState: fetchTreeState,
          scan: scan,
          depth: 0,
        );
      } catch (_) {
        // The keeping after the sync makes them as before.
        return null;
      }
    }
    final now = state._witnessCursor;
    if (now == null ||
        now.nextHeight != cursor.nextHeight ||
        now.priorBlockHash != cursor.priorBlockHash) {
      return null;
    }
    return tip - depth;
  }

  @override
  Map<String, String>? trackedFor(
    ZcashLightwalletdSyncCursor cursor, {
    required int end,
    required int tip,
  }) {
    // Before Ironwood there are no notes to witness, and the scan would
    // build the Orchard tree for nothing. Above the depth, the witnesses
    // would be rooted past the anchor of a send.
    if (state._keeping ||
        cursor.priorIronwoodFrontier == null ||
        end > tip - depth) {
      return null;
    }
    final unspent = state._unspentIronwood();
    final position = state._witnessCursor;
    if (position == null) {
      // Notes that have no witness yet are the next keeping's to start.
      return unspent.isEmpty ? const {} : null;
    }
    if (position.nextHeight != cursor.nextHeight ||
        position.priorBlockHash != cursor.priorBlockHash ||
        unspent.any((note) => note.witness == null)) {
      return null;
    }
    return {
      for (final note in unspent)
        ZcashWalletSyncState._noteKey(note): note.witness!,
    };
  }

  @override
  void advanced(
    ZcashScanResult result, {
    required int start,
    required int end,
    required Map<String, String> tracked,
    required ZcashLightwalletdSyncCursor next,
  }) {
    try {
      state._takeWitnesses(result, from: start, to: end, tracked: tracked);
    } on ZcashModelException {
      // The witnesses were dropped: the next keeping makes them again. The
      // sync's own work stands.
      return;
    }
    state._witnessCursor = next;
  }

  @override
  void refused() => state.forgetIronwoodWitnesses();
}

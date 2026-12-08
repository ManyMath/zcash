import 'package:fixnum/fixnum.dart';
import 'package:test/test.dart';
import 'package:zcash/zcash.dart';

const _fingerprint = 'kept-witnesses-test';

List<int> _hashBytes(int height, {int chain = 0}) {
  final bytes = List<int>.filled(32, 0);
  bytes[0] = chain;
  bytes[1] = height & 0xff;
  bytes[2] = (height >> 8) & 0xff;
  return bytes;
}

String _hashHex(int height, {int chain = 0}) => [
  for (final b in _hashBytes(height, chain: chain))
    b.toRadixString(16).padLeft(2, '0'),
].join();

String _txOf(int height) => height.toRadixString(16).padLeft(2, '0') * 32;

String _nullifierOf(int height) =>
    (height + 1).toRadixString(16).padLeft(2, '0') * 32;

String _keyOf(int height) => '${_txOf(height)}:0';

/// The witness a scan that ended at [height] makes, or advances one to.
String _witnessAt(int height) => height.toRadixString(16).padLeft(4, '0');

/// The note of the block at [height]: as a sync stores it, or with a
/// [witness] and what it is rebuilt from, as a scan that is asked for
/// witnesses reports it.
ZcashScannedNote _note(int height, {String? witness}) => ZcashScannedNote(
  height: height,
  tx: _txOf(height),
  output: 0,
  value: 1000,
  pool: 'ironwood',
  nullifier: _nullifierOf(height),
  commitmentPosition: height,
  witness: witness,
  recipient: witness == null ? null : 'u1test',
  rseed: witness == null ? null : '33' * 32,
  rho: witness == null ? null : '44' * 32,
  noteVersion: witness == null ? null : 'v3',
);

/// A chain of empty blocks whose scans witness the notes at [noteHeights]
/// and advance the witnesses they are given.
class _Source {
  _Source({required this.noteHeights, this.forkedFrom});

  final List<int> noteHeights;

  /// The blocks from this height on are of another chain.
  final int? forkedFrom;

  final List<(int, int)> fetched = [];
  final List<int> treeStates = [];
  final List<Map<String, String>> tracked = [];
  Object? scanFailure;
  Object? fetchFailure;

  int _chainAt(int height) =>
      forkedFrom != null && height >= forkedFrom! ? 1 : 0;

  Future<ZcashLightwalletdScanSource> fetchRange(int start, int end) async {
    if (fetchFailure != null) throw fetchFailure!;
    fetched.add((start, end));
    return ZcashLightwalletdScanSource([
      for (var height = start; height <= end; height++)
        CompactBlock()
          ..height = Int64(height)
          ..hash = _hashBytes(height, chain: _chainAt(height))
          ..prevHash = _hashBytes(height - 1, chain: _chainAt(height - 1)),
    ]);
  }

  Future<TreeState> fetchTreeState(int height) async {
    treeStates.add(height);
    return TreeState(
      hash: reverseTxidByteOrder(_hashHex(height, chain: _chainAt(height))),
      height: height,
      time: 0,
      ironwood: ShieldedTree(finalState: 'tree-$height'),
    );
  }

  Future<ZcashScanResult> scan(ScanInputEnvelope envelope) async {
    if (scanFailure != null) throw scanFailure!;
    final range = envelope.range!;
    expect(envelope.includeOrchardWitnesses, isTrue);
    expect(envelope.priorIronwoodFrontier, 'tree-${range.start - 1}');
    final given = envelope.trackedWitnesses?.ironwood ?? const {};
    tracked.add(given);
    for (final witness in given.values) {
      // A witness continues from the tree the piece before ended on.
      expect(witness, _witnessAt(range.start - 1));
    }
    final found = [
      for (final height in noteHeights)
        if (range.start <= height && height <= range.end)
          _note(height, witness: _witnessAt(range.end)),
    ];
    return ZcashScanResult(
      scannedBlocks: range.end - range.start + 1,
      discoveredNotes: found.length,
      totalValue: 1000 * found.length,
      scannedHeightRange: range,
      notes: found,
      advancedWitnesses: ZcashTrackedWitnesses(
        ironwood: {for (final id in given.keys) id: _witnessAt(range.end)},
      ),
    );
  }

  /// What a sync's scan gives: without witnesses unless it carries them.
  Future<ZcashScanResult> syncScan(ScanInputEnvelope envelope) async {
    if (envelope.includeOrchardWitnesses) return scan(envelope);
    final range = envelope.range!;
    plain.add((range.start, range.end));
    final found = [
      for (final height in noteHeights)
        if (range.start <= height && height <= range.end) _note(height),
    ];
    return ZcashScanResult(
      scannedBlocks: range.end - range.start + 1,
      discoveredNotes: found.length,
      totalValue: 1000 * found.length,
      scannedHeightRange: range,
      notes: found,
    );
  }

  final List<(int, int)> plain = [];

  ZcashChainSync? _sync;
  int _tip = 0;

  /// Syncs [wallet] to [tip] with the one sync a wallet has, as the app
  /// does on each refresh.
  Future<ZcashSyncOutcome> sync(
    ZcashWalletSyncState wallet, {
    required int tip,
    int rangeSize = 30,
  }) {
    _tip = tip;
    return (_sync ??= wallet.syncThrough(
      chainTip: () async => _tip,
      fetchRange: fetchRange,
      fetchTreeState: fetchTreeState,
      scan: syncScan,
      servedBlockHashAt: (height) async => _hashHex(height),
      network: 'regtest',
      rangeSize: rangeSize,
      witnessDepth: 3,
    )).syncToTip();
  }

  Future<void> keep(
    ZcashWalletSyncState wallet, {
    int rangeSize = 30,
    Future<void> Function()? onAdvanced,
    void Function(int, int)? onProgress,
  }) => wallet.keepIronwoodWitnesses(
    fetchRange: fetchRange,
    fetchTreeState: fetchTreeState,
    scan: scan,
    rangeSize: rangeSize,
    onAdvanced: onAdvanced,
    onProgress: onProgress,
  );
}

ZcashScanResult _coverage(int start, int end) => ZcashScanResult(
  scannedBlocks: end - start + 1,
  discoveredNotes: 0,
  totalValue: 0,
  scannedHeightRange: CompactBlockScanRange(start: start, end: end),
  notes: const [],
);

/// A wallet that has synced blocks 100 to [through], with a note at each of
/// [noteHeights], the ones at [spent] spent in the block after them.
ZcashWalletSyncState _wallet({
  required int through,
  List<int> noteHeights = const [],
  List<int> spent = const [],
  Map<String, Object?>? keptFrom,
  bool ironwoodActive = true,
}) {
  final ironwood = IronwoodNoteStore()
    ..apply(_coverage(100, through), accountFingerprint: _fingerprint);
  for (final height in noteHeights) {
    ironwood.apply(
      ZcashScanResult(
        scannedBlocks: 1,
        discoveredNotes: 1,
        totalValue: 1000,
        scannedHeightRange: CompactBlockScanRange(start: height, end: height),
        notes: [_note(height)],
        spends: [
          if (spent.contains(height))
            ZcashObservedSpend(
              height: height + 1,
              tx: _txOf(height + 1),
              pool: 'ironwood',
              nullifier: _nullifierOf(height),
              index: 0,
            ),
        ],
      ),
      accountFingerprint: _fingerprint,
    );
  }
  final wallet = ZcashWalletSyncState(
    network: ZcashAddressNetwork.regtest,
    cursor: ZcashLightwalletdSyncCursor(
      nextHeight: through + 1,
      priorIronwoodFrontier: ironwoodActive ? 'tree-$through' : null,
      priorBlockHash: _hashHex(through),
      trail: ZcashChainTrail(
        checkpoints: [
          ZcashChainCheckpoint(height: through, blockHash: _hashHex(through)),
        ],
      ),
    ),
    accountFingerprint: _fingerprint,
    sapling: SaplingNoteStore()
      ..apply(_coverage(100, through), accountFingerprint: _fingerprint),
    orchard: OrchardNoteStore()
      ..apply(_coverage(100, through), accountFingerprint: _fingerprint),
    ironwood: ironwood,
  );
  if (keptFrom == null) return wallet;
  // The witnesses an earlier state of the wallet wrote down, with the notes
  // this one has synced since.
  final earlier = {
    for (final note
        in ((keptFrom['ironwood'] as Map)['notes'] as List)
            .cast<Map<String, Object?>>())
      '${note['tx']}:${note['output']}': note['witness'] as String?,
  };
  final document = wallet.toJson();
  for (final note
      in ((document['ironwood'] as Map)['notes'] as List)
          .cast<Map<String, Object?>>()) {
    final witness = earlier['${note['tx']}:${note['output']}'];
    if (witness != null) note['witness'] = witness;
  }
  document['witness_cursor'] = keptFrom['witness_cursor'];
  return ZcashWalletSyncState.fromJson(document);
}

Map<String, String?> _witnesses(ZcashWalletSyncState wallet) => {
  for (final note in wallet.ironwood.notes)
    '${note.tx}:${note.output}': note.witness,
};

void main() {
  test('the first call reads from the earliest unspent note to three blocks '
      'below the wallet, in pieces', () async {
    final wallet = _wallet(through: 200, noteHeights: [120, 150]);
    final source = _Source(noteHeights: [120, 150]);
    final progress = <(int, int)>[];
    final written = <int?>[];

    expect(wallet.witnessedThrough, isNull);
    await source.keep(
      wallet,
      onProgress: (scanned, total) => progress.add((scanned, total)),
      onAdvanced: () async => written.add(wallet.witnessedThrough),
    );

    expect(source.treeStates.first, 119);
    expect(source.fetched, [(120, 149), (150, 179), (180, 197)]);
    expect(source.tracked, [
      <String, String>{},
      {_keyOf(120): _witnessAt(149)},
      {_keyOf(120): _witnessAt(179), _keyOf(150): _witnessAt(179)},
    ]);
    expect(progress, [(30, 78), (60, 78), (78, 78)]);
    // After each piece the notes and the position agree.
    expect(written, [149, 179, 197]);
    expect(wallet.witnessedThrough, 197);
    expect(wallet.witnessedBlockHash, _hashHex(197));
    expect(_witnesses(wallet), {
      _keyOf(120): _witnessAt(197),
      _keyOf(150): _witnessAt(197),
    });
    // What a note is rebuilt from is reported only by a scan that makes
    // witnesses: the notes have it now, and a spend can use them.
    expect(wallet.ironwood.notes.map((note) => note.rseed), [
      '33' * 32,
      '33' * 32,
    ]);
    expect(wallet.ironwood.noteSet.spendable, hasLength(2));
    expect(
      ZcashWalletSyncState.fromJson(wallet.toJson()).ironwood.noteSet.spendable,
      hasLength(2),
    );
    // The sync's own position is where it was.
    expect(wallet.cursor.nextHeight, 201);
  });

  test('a sync carries the witnesses through the blocks it scans to the '
      'anchor depth, and one after a pause carries them on', () async {
    final wallet = _wallet(through: 100);
    final source = _Source(noteHeights: [120, 150]);

    expect(await source.sync(wallet, tip: 200), isA<ZcashSyncCaughtUp>());

    // The range that reaches three blocks below the tip ends there.
    expect(source.fetched, [
      (101, 130),
      (131, 160),
      (161, 190),
      (191, 197),
      (198, 200),
    ]);
    expect(source.tracked, [
      <String, String>{},
      {_keyOf(120): _witnessAt(130)},
      {_keyOf(120): _witnessAt(160), _keyOf(150): _witnessAt(160)},
      {_keyOf(120): _witnessAt(190), _keyOf(150): _witnessAt(190)},
    ]);
    expect(source.plain, [(198, 200)]);
    expect(wallet.witnessedThrough, 197);
    expect(_witnesses(wallet), {
      _keyOf(120): _witnessAt(197),
      _keyOf(150): _witnessAt(197),
    });
    expect(wallet.ironwood.notes.map((note) => note.rseed), [
      '33' * 32,
      '33' * 32,
    ]);
    expect(
      ZcashWalletSyncState.fromJson(wallet.toJson()).witnessedThrough,
      197,
    );
    // The keeping has nothing left to read.
    source.fetched.clear();
    await source.keep(wallet);
    expect(source.fetched, isEmpty);

    // Fifty blocks later the three between the witnesses and the sync are
    // read for them first, and the sync carries them on.
    source
      ..fetched.clear()
      ..plain.clear();
    await source.sync(wallet, tip: 250);
    expect(source.fetched, [(198, 200), (201, 230), (231, 247), (248, 250)]);
    expect(source.plain, [(248, 250)]);
    expect(wallet.witnessedThrough, 247);
    source.fetched.clear();
    await source.keep(wallet);
    expect(source.fetched, isEmpty);

    // Two blocks later the anchor is not past the sync's position: the
    // sync reads them without, and the keeping reads the two below them.
    source
      ..fetched.clear()
      ..plain.clear();
    await source.sync(wallet, tip: 252);
    expect(source.fetched, [(251, 252)]);
    expect(source.plain, [(251, 252)]);
    await source.keep(wallet);
    expect(source.fetched, [(251, 252), (248, 249)]);
    expect(wallet.witnessedThrough, 249);
    expect(_witnesses(wallet), {
      _keyOf(120): _witnessAt(249),
      _keyOf(150): _witnessAt(249),
    });

    // A server behind the last reports a lower tip: the sync reads nothing,
    // and neither does the keeping.
    source.fetched.clear();
    await source.sync(wallet, tip: 251);
    await source.keep(wallet);
    expect(source.fetched, isEmpty);
    expect(wallet.witnessedThrough, 249);
    expect(_witnesses(wallet).values, everyElement(isNotNull));
  });

  test('a sync carries no witnesses before Ironwood, for notes that have '
      'none, or when the scan refuses them', () async {
    // Before Ironwood the tree states have no Ironwood frontier.
    final before = _wallet(through: 100, ironwoodActive: false);
    final source = _Source(noteHeights: [120]);
    final ironwoodLess = _NoIronwoodSource(source);
    await before
        .syncThrough(
          chainTip: () async => 160,
          fetchRange: source.fetchRange,
          fetchTreeState: ironwoodLess.fetchTreeState,
          scan: source.syncScan,
          servedBlockHashAt: (height) async => _hashHex(height),
          network: 'regtest',
          rangeSize: 30,
          witnessDepth: 3,
        )
        .syncToTip();
    expect(source.tracked, isEmpty);
    expect(before.witnessedThrough, isNull);

    // A note synced without a witness is the keeping's to witness.
    final unwitnessed = _wallet(through: 130, noteHeights: [120]);
    final later = _Source(noteHeights: [120]);
    await later.sync(unwitnessed, tip: 200);
    expect(later.tracked, isEmpty);
    expect(unwitnessed.witnessedThrough, isNull);

    // A scan that refuses what it was given scans the blocks without them,
    // and the witnesses are dropped.
    final refusing = _wallet(through: 100);
    final refused = _RefusingSource(noteHeights: [120]);
    expect(await refused.sync(refusing, tip: 200), isA<ZcashSyncCaughtUp>());
    expect(refusing.cursor.nextHeight, 201);
    expect(refusing.witnessedThrough, isNull);
    expect(refusing.ironwood.notes.single.witness, isNull);

    // So does one that fails with them for any other reason.
    final failing = _wallet(through: 100);
    final fails = _FailingWitnessSource(noteHeights: [120]);
    expect(await fails.sync(failing, tip: 200), isA<ZcashSyncCaughtUp>());
    expect(failing.cursor.nextHeight, 201);
    expect(failing.witnessedThrough, isNull);
    expect(fails.plain.first, (101, 130));
  });

  test('a later call reads the blocks since, and a restored wallet goes on '
      'from what it wrote down', () async {
    final first = _wallet(through: 200, noteHeights: [120]);
    await _Source(noteHeights: [120]).keep(first);

    final wallet = _wallet(
      through: 210,
      noteHeights: [120, 204],
      keptFrom: first.toJson(),
    );
    expect(wallet.witnessedThrough, 197);
    final source = _Source(noteHeights: [120, 204]);
    await source.keep(wallet);

    expect(source.fetched, [(198, 207)]);
    expect(source.treeStates, [207]);
    expect(source.tracked, [
      {_keyOf(120): _witnessAt(197)},
    ]);
    expect(wallet.witnessedThrough, 207);
    expect(_witnesses(wallet), {
      _keyOf(120): _witnessAt(207),
      _keyOf(204): _witnessAt(207),
    });

    // Nothing new: nothing is read.
    final idle = _Source(noteHeights: [120, 204]);
    await idle.keep(wallet);
    expect(idle.fetched, isEmpty);
    expect(wallet.witnessedThrough, 207);
  });

  test('a note above the witnessed height has no witness until the chain '
      'has grown past it', () async {
    final wallet = _wallet(through: 200, noteHeights: [120, 199]);
    await _Source(noteHeights: [120, 199]).keep(wallet);

    expect(wallet.witnessedThrough, 197);
    expect(_witnesses(wallet), {
      _keyOf(120): _witnessAt(197),
      _keyOf(199): null,
    });
  });

  test('a spent note loses its witness, and the blocks up to the next '
      'unspent note are not read', () async {
    final first = _wallet(through: 200, noteHeights: [120]);
    await _Source(noteHeights: [120]).keep(first);

    final wallet = _wallet(
      through: 400,
      noteHeights: [120, 380],
      spent: [120],
      keptFrom: first.toJson(),
    );
    final source = _Source(noteHeights: [120, 380]);
    await source.keep(wallet);

    expect(source.treeStates.first, 379);
    expect(source.fetched, [(380, 397)]);
    expect(_witnesses(wallet), {
      _keyOf(120): null,
      _keyOf(380): _witnessAt(397),
    });

    // With every note spent there is nothing to keep.
    final empty = _wallet(
      through: 400,
      noteHeights: [120],
      spent: [120],
      keptFrom: first.toJson(),
    );
    final unused = _Source(noteHeights: [120]);
    await unused.keep(empty);
    expect(unused.fetched, isEmpty);
    expect(empty.witnessedThrough, isNull);
    expect(_witnesses(empty), {_keyOf(120): null});
  });

  test('an old note that has no witness yet starts the witnesses over from '
      'it', () async {
    final first = _wallet(through: 200, noteHeights: [150]);
    await _Source(noteHeights: [150]).keep(first);

    // A rescan found a note below the witnessed height.
    final wallet = _wallet(
      through: 200,
      noteHeights: [110, 150],
      keptFrom: first.toJson(),
    );
    final source = _Source(noteHeights: [110, 150]);
    await source.keep(wallet, rangeSize: 1000);

    expect(source.treeStates.first, 109);
    expect(source.fetched, [(110, 197)]);
    expect(_witnesses(wallet), {
      _keyOf(110): _witnessAt(197),
      _keyOf(150): _witnessAt(197),
    });
  });

  test('witnesses of another chain are dropped', () async {
    final first = _wallet(through: 200, noteHeights: [120]);
    await _Source(noteHeights: [120]).keep(first);

    // The chain parted below the witnessed height.
    final wallet = _wallet(
      through: 210,
      noteHeights: [120],
      keptFrom: first.toJson(),
    );
    final forked = _Source(noteHeights: [120], forkedFrom: 190);
    await forked.keep(wallet);

    expect(wallet.witnessedThrough, isNull);
    expect(_witnesses(wallet), {_keyOf(120): null});

    // The next call makes them again.
    final source = _Source(noteHeights: [120]);
    await source.keep(wallet, rangeSize: 1000);
    expect(source.fetched, [(120, 207)]);
    expect(wallet.witnessedThrough, 207);

    // A chain shorter than the witnessed height, which has another block
    // there, does the same.
    ZcashWalletSyncState shorter() =>
        _wallet(through: 199, noteHeights: [120], keptFrom: first.toJson());
    final cut = shorter();
    expect(cut.witnessedThrough, 197);
    final again = _Source(noteHeights: [120], forkedFrom: 197);
    await again.keep(cut, rangeSize: 1000);
    expect(again.fetched, [(197, 197), (120, 196)]);
    expect(cut.witnessedThrough, 196);

    // A server behind the last, whose block there is the same, leaves them.
    final behind = shorter();
    final lagging = _Source(noteHeights: [120]);
    await lagging.keep(behind, rangeSize: 1000);
    expect(lagging.fetched, [(197, 197)]);
    expect(behind.witnessedThrough, 197);
    expect(_witnesses(behind), {_keyOf(120): _witnessAt(197)});
  });

  test('a scan that refuses a witness drops them, and a server that does '
      'not answer leaves them', () async {
    final first = _wallet(through: 200, noteHeights: [120]);
    await _Source(noteHeights: [120]).keep(first);
    ZcashWalletSyncState later() =>
        _wallet(through: 210, noteHeights: [120], keptFrom: first.toJson());

    final unreachable = later();
    await expectLater(
      (_Source(
        noteHeights: [120],
      )..fetchFailure = StateError('unavailable')).keep(unreachable),
      throwsStateError,
    );
    expect(unreachable.witnessedThrough, 197);
    expect(_witnesses(unreachable), {_keyOf(120): _witnessAt(197)});

    final cancelled = later();
    await expectLater(
      (_Source(
        noteHeights: [120],
      )..scanFailure = StateError('the scan was stopped')).keep(cancelled),
      throwsStateError,
    );
    expect(cancelled.witnessedThrough, 197);

    final refused = later();
    await expectLater(
      (_Source(noteHeights: [120])
            ..scanFailure = StateError(
              'scan_compact_blocks failed [tracked_witness_mismatch] a '
              'tracked witness is not rooted at prior_ironwood_frontier',
            ))
          .keep(refused),
      throwsStateError,
    );
    expect(refused.witnessedThrough, isNull);
    expect(_witnesses(refused), {_keyOf(120): null});
  });

  test('a scan that has no witness for a note the wallet holds is '
      'refused', () async {
    final wallet = _wallet(through: 200, noteHeights: [120, 150]);
    // This chain has no note at 150.
    await expectLater(
      _Source(noteHeights: [120]).keep(wallet, rangeSize: 1000),
      throwsA(isA<ZcashModelException>()),
    );
    expect(wallet.witnessedThrough, isNull);
    expect(_witnesses(wallet), {_keyOf(120): null, _keyOf(150): null});
  });

  test('a document whose witnesses are above the wallet position is read '
      'without them', () async {
    final first = _wallet(through: 200, noteHeights: [120]);
    await _Source(noteHeights: [120]).keep(first);
    expect(ZcashWalletSyncState.fromJson(first.toJson()).witnessedThrough, 197);

    final behind = _wallet(
      through: 150,
      noteHeights: [120],
      keptFrom: first.toJson(),
    );
    expect(behind.witnessedThrough, isNull);
    // Nor with the witnesses that were rooted there.
    expect(_witnesses(behind).values, everyElement(isNull));
    // A document of a build that kept none has no such field.
    expect(
      _wallet(through: 150).toJson().containsKey('witness_cursor'),
      isFalse,
    );
  });

  test('a scan that finds a note other than the wallet holds it is '
      'refused', () async {
    final wallet = _wallet(through: 200, noteHeights: [120]);
    final source = _Source(noteHeights: [120]);
    await expectLater(
      wallet.keepIronwoodWitnesses(
        fetchRange: source.fetchRange,
        fetchTreeState: source.fetchTreeState,
        scan: (envelope) async {
          final result = await source.scan(envelope);
          return ZcashScanResult(
            scannedBlocks: result.scannedBlocks,
            discoveredNotes: 1,
            totalValue: 2000,
            scannedHeightRange: result.scannedHeightRange,
            notes: [
              ZcashScannedNote(
                height: 120,
                tx: _txOf(120),
                output: 0,
                value: 2000,
                pool: 'ironwood',
                nullifier: _nullifierOf(120),
                commitmentPosition: 120,
                witness: _witnessAt(197),
              ),
            ],
            advancedWitnesses: result.advancedWitnesses,
          );
        },
      ),
      throwsA(isA<ZcashModelException>()),
    );
    expect(wallet.witnessedThrough, isNull);
    expect(wallet.ironwood.notes.single.value, 1000);
  });

  test('two calls at once are refused', () async {
    final wallet = _wallet(through: 200, noteHeights: [120]);
    final source = _Source(noteHeights: [120]);
    final running = source.keep(wallet);
    await expectLater(source.keep(wallet), throwsA(isA<ZcashModelException>()));
    await running;
    expect(wallet.witnessedThrough, 197);
  });
}

/// A chain before Ironwood: its tree states have no Ironwood frontier.
class _NoIronwoodSource {
  _NoIronwoodSource(this.source);

  final _Source source;

  Future<TreeState> fetchTreeState(int height) async {
    final state = await source.fetchTreeState(height);
    return TreeState(hash: state.hash, height: height, time: 0);
  }
}

/// A chain whose scans refuse the witnesses they are given once there are
/// any.
class _RefusingSource extends _Source {
  _RefusingSource({required super.noteHeights});

  @override
  Future<ZcashScanResult> scan(ScanInputEnvelope envelope) async {
    if (envelope.trackedWitnesses?.ironwood.isNotEmpty ?? false) {
      throw StateError('tracked_witness_mismatch');
    }
    return super.scan(envelope);
  }
}

class _FailingWitnessSource extends _Source {
  _FailingWitnessSource({required super.noteHeights});

  @override
  Future<ZcashScanResult> scan(ScanInputEnvelope envelope) async {
    if (envelope.includeOrchardWitnesses) throw StateError('the scan failed');
    return super.scan(envelope);
  }
}

@TestOn('vm')
library;

import 'package:fixnum/fixnum.dart';
import 'package:test/test.dart';
import 'package:zcash_flutter/zcash_flutter.dart';

const _account = 'account-7';
const _tx = '1111111111111111111111111111111111111111111111111111111111111111';
const _nullifier =
    '2222222222222222222222222222222222222222222222222222222222222222';

List<int> _hashBytes(int height) {
  final bytes = List<int>.filled(32, 0);
  bytes[0] = height & 0xff;
  bytes[1] = (height >> 8) & 0xff;
  return bytes;
}

String _hashHex(int height) => [
  for (final byte in _hashBytes(height)) byte.toRadixString(16).padLeft(2, '0'),
].join();

CompactBlock _block(int height) => CompactBlock()
  ..height = Int64(height)
  ..hash = _hashBytes(height)
  ..prevHash = _hashBytes(height - 1)
  ..chainMetadata = (ChainMetadata()
    ..saplingCommitmentTreeSize = 0
    ..orchardCommitmentTreeSize = 0
    ..ironwoodCommitmentTreeSize = 1);

TreeState _treeState(
  int height, {
  String ironwood = 'frontier',
  String sapling = '',
}) => TreeState(
  height: height,
  hash: reverseTxidByteOrder(_hashHex(height)),
  time: 0,
  sapling: ShieldedTree(finalState: sapling),
  orchard: const ShieldedTree(finalState: ''),
  ironwood: ShieldedTree(finalState: ironwood),
);

const _rseed =
    '3333333333333333333333333333333333333333333333333333333333333333';

ZcashScannedNote _note({
  int height = 20,
  int value = 50000,
  String? witness,
  String pool = 'ironwood',
  String? rseed = _rseed,
  String? rcm,
}) => ZcashScannedNote(
  height: height,
  tx: _tx,
  output: 0,
  value: value,
  pool: pool,
  nullifier: _nullifier,
  commitmentPosition: 0,
  witness: witness,
  recipient: pool == 'sapling' ? 'zregtestsapling1test' : 'u1test',
  rseed: rseed,
  rcm: rcm,
  rho: pool == 'sapling'
      ? null
      : '4444444444444444444444444444444444444444444444444444444444444444',
  noteVersion: pool == 'sapling' ? null : 'v3',
);

ZcashWalletSyncState _restoredWallet({String pool = 'ironwood'}) {
  final discovered = ZcashScanResult(
    scannedBlocks: 1,
    discoveredNotes: 1,
    totalValue: 50000,
    notes: [_note(witness: '55' * 40, pool: pool)],
    scannedHeightRange: const CompactBlockScanRange(start: 20, end: 20),
  );
  final sapling = SaplingNoteStore()
    ..apply(discovered, accountFingerprint: _account);
  final orchard = OrchardNoteStore()
    ..apply(discovered, accountFingerprint: _account);
  final ironwood = IronwoodNoteStore()
    ..apply(discovered, accountFingerprint: _account);
  final wallet = ZcashWalletSyncState(
    network: ZcashAddressNetwork.regtest,
    cursor: ZcashLightwalletdSyncCursor.origin(height: 21),
    accountFingerprint: _account,
    sapling: sapling,
    orchard: orchard,
    ironwood: ironwood,
  );
  return ZcashWalletSyncState.fromJson(wallet.toJson());
}

class _FakeSource implements ZcashSpendMaterialSource {
  _FakeSource({
    this.reacquiredValue = 50000,
    this.reorgOnRecheck = false,
    this.treeReorgOnRecheck = false,
    this.boundaryAnchor =
        'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  });

  final int reacquiredValue;
  final bool reorgOnRecheck;
  final bool treeReorgOnRecheck;
  final String boundaryAnchor;
  final List<(int, int)> ranges = [];
  final List<int> treeStates = [];
  ScanInputEnvelope? envelope;

  @override
  String get network => 'regtest';

  @override
  Future<ZcashLightwalletdScanSource> fetchRange(int start, int end) async {
    ranges.add((start, end));
    if (start == end && reorgOnRecheck) {
      return ZcashLightwalletdScanSource([
        _block(end)..hash = List<int>.filled(32, 0xee),
      ]);
    }
    return ZcashLightwalletdScanSource([
      for (var height = start; height <= end; height++) _block(height),
    ]);
  }

  @override
  Future<TreeState> fetchTreeState(int height) async {
    treeStates.add(height);
    if (height == 25 && treeReorgOnRecheck && treeStates.length == 3) {
      return _treeState(height, ironwood: 'changed-frontier');
    }
    return _treeState(height);
  }

  @override
  Future<ZcashScanResult> scan(ScanInputEnvelope input) async {
    if (input.blocks.isEmpty) {
      return ZcashScanResult(
        scannedBlocks: 0,
        discoveredNotes: 0,
        totalValue: 0,
        notes: const [],
        ironwoodAnchor: boundaryAnchor,
      );
    }
    envelope = input;
    return ZcashScanResult(
      scannedBlocks: input.blocks.length,
      discoveredNotes: 1,
      totalValue: reacquiredValue,
      notes: [_note(value: reacquiredValue, witness: 'aa')],
      scannedHeightRange: input.range,
      ironwoodAnchor:
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    );
  }
}

/// A chain whose scans witness the note of [pool] in block 20 with the
/// height the scan ended on, as two hex digits, and advance a witness they
/// are given to that height.
/// A [_ChunkSource] of Sapling notes whose server reports one complete
/// subtree, and whose scan of no blocks completes the witnesses it is given
/// with the subtree roots.
class _SubtreeSource extends _ChunkSource implements ZcashSubtreeRootSource {
  _SubtreeSource({
    required this.completedAt,
    this.fails = false,
    this.completes = true,
  }) : super(pool: 'sapling', rseed: _rseed);

  static const subtreeRoot =
      'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';
  static const completed = 'c0';

  final int completedAt;
  final bool fails;
  final bool completes;
  final List<ScanInputEnvelope> boundaries = [];

  @override
  Future<List<ZcashSubtreeRoot>> fetchSubtreeRoots(String pool) async {
    if (fails) throw Exception('unimplemented');
    return [
      ZcashSubtreeRoot(rootHex: subtreeRoot, completingHeight: completedAt),
    ];
  }

  @override
  Future<ZcashScanResult> scan(ScanInputEnvelope input) async {
    if (input.blocks.isNotEmpty) return super.scan(input);
    boundaries.add(input);
    final tracked = input.trackedWitnesses?.sapling ?? const <String, String>{};
    return _result(
      blocks: 0,
      advanced: input.subtreeRoots == null || !completes
          ? null
          : ZcashTrackedWitnesses(
              sapling: {for (final id in tracked.keys) id: completed},
            ),
    );
  }
}

class _ChunkSource implements ZcashSpendMaterialSource {
  _ChunkSource({
    this.pool = 'ironwood',
    this.advances = true,
    this.rseed,
    this.rcm,
  });

  final String pool;
  final bool advances;
  final String? rseed;
  final String? rcm;
  final List<(int, int)> ranges = [];
  final List<int> treeStates = [];
  final List<ScanInputEnvelope> envelopes = [];

  static const _root =
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

  static String _witnessAt(int height) =>
      height.toRadixString(16).padLeft(2, '0');

  @override
  String get network => 'regtest';

  @override
  Future<ZcashLightwalletdScanSource> fetchRange(int start, int end) async {
    ranges.add((start, end));
    return ZcashLightwalletdScanSource([
      for (var height = start; height <= end; height++) _block(height),
    ]);
  }

  @override
  Future<TreeState> fetchTreeState(int height) async {
    treeStates.add(height);
    return _treeState(height, sapling: 'frontier');
  }

  ZcashScanResult _result({
    required int blocks,
    List<ZcashScannedNote> notes = const [],
    CompactBlockScanRange? range,
    ZcashTrackedWitnesses? advanced,
  }) => ZcashScanResult(
    scannedBlocks: blocks,
    discoveredNotes: notes.length,
    totalValue: notes.fold(0, (sum, note) => sum + note.value),
    notes: notes,
    scannedHeightRange: range,
    saplingAnchor: pool == 'sapling' ? _root : null,
    ironwoodAnchor: pool == 'ironwood' ? _root : null,
    advancedWitnesses: advanced,
  );

  @override
  Future<ZcashScanResult> scan(ScanInputEnvelope input) async {
    if (input.blocks.isEmpty) return _result(blocks: 0);
    envelopes.add(input);
    final range = input.range!;
    final tracked =
        input.trackedWitnesses?.forPoolNamed(pool) ?? const <String, String>{};
    for (final witness in tracked.values) {
      // Each piece continues the witness the piece before it ended on.
      expect(witness, _witnessAt(range.start - 1));
    }
    return _result(
      blocks: input.blocks.length,
      notes: [
        if (range.start <= 20 && 20 <= range.end)
          _note(
            witness: _witnessAt(range.end),
            pool: pool,
            rseed: pool == 'sapling' ? rseed : _rseed,
            rcm: rcm,
          ),
      ],
      range: range,
      advanced: advances
          ? ZcashTrackedWitnesses.forPool(pool, {
              for (final id in tracked.keys) id: _witnessAt(range.end),
            })
          : null,
    );
  }
}

void main() {
  test('a long range is scanned in pieces that carry the witnesses', () async {
    final wallet = _restoredWallet();
    final source = _ChunkSource();
    final progress = <(int, int)>[];

    final material = await acquireNativeSpendMaterial(
      wallet: wallet,
      request: ZcashSpendMaterialRequest.ironwood(
        accountFingerprint: wallet.accountFingerprint,
        notes: wallet.ironwood.notes,
        anchorHeight: 25,
      ),
      source: source,
      chunkBlocks: 2,
      onProgress: (scanned, total) => progress.add((scanned, total)),
    );

    // Three pieces, then the anchor block again for the reorg check.
    expect(source.ranges, [(20, 21), (22, 23), (24, 25), (25, 25)]);
    expect(source.treeStates, [19, 21, 23, 25, 25]);
    expect(progress, [(2, 6), (4, 6), (6, 6)]);
    expect(source.envelopes.first.trackedWitnesses!.isEmpty, isTrue);
    expect(source.envelopes[1].trackedWitnesses!.ironwood, {'$_tx:0': '15'});
    expect(source.envelopes[2].trackedWitnesses!.ironwood, {'$_tx:0': '17'});
    expect(source.envelopes.every((e) => e.includeOrchardWitnesses), isTrue);
    // The witness is the one the last piece ended on.
    expect(material.notes.single.witness, '19');
    expect(material.scan.scannedBlocks, 6);
    expect(material.scan.scannedHeightRange!.start, 20);
    expect(material.scan.scannedHeightRange!.end, 25);
    expect(material.anchorBlockHash, _hashHex(25));
  });

  test('a native scan that does not carry witnesses is refused', () async {
    final wallet = _restoredWallet();

    await expectLater(
      acquireNativeSpendMaterial(
        wallet: wallet,
        request: ZcashSpendMaterialRequest.ironwood(
          accountFingerprint: wallet.accountFingerprint,
          notes: wallet.ironwood.notes,
          anchorHeight: 25,
        ),
        source: _ChunkSource(advances: false),
        chunkBlocks: 2,
      ),
      throwsA(
        isA<ZcashModelException>().having(
          (e) => e.message,
          'message',
          contains('did not advance the witnesses'),
        ),
      ),
    );
  });

  test('Sapling notes are witnessed against the Sapling tree', () async {
    final wallet = _restoredWallet(pool: 'sapling');
    ZcashSpendMaterialRequest request() => ZcashSpendMaterialRequest.forPool(
      pool: 'sapling',
      accountFingerprint: wallet.accountFingerprint,
      notes: wallet.sapling.notes,
      anchorHeight: 25,
    );
    final source = _ChunkSource(pool: 'sapling', rseed: _rseed);

    final material = await acquireNativeSpendMaterial(
      wallet: wallet,
      request: request(),
      source: source,
      chunkBlocks: 4,
    );

    expect(source.ranges, [(20, 23), (24, 25), (25, 25)]);
    expect(source.envelopes.every((e) => e.includeSaplingWitnesses), isTrue);
    expect(source.envelopes.any((e) => e.includeOrchardWitnesses), isFalse);
    expect(source.envelopes.first.watchedNullifiers!.sapling, [_nullifier]);
    expect(source.envelopes.last.trackedWitnesses!.sapling, {'$_tx:0': '17'});
    expect(material.pool, 'sapling');
    expect(material.anchor, _ChunkSource._root);
    expect(material.notes.single.witness, '19');

    // A note from before ZIP 212 is rebuilt from its commitment randomness.
    final old = await acquireNativeSpendMaterial(
      wallet: wallet,
      request: request(),
      source: _ChunkSource(pool: 'sapling', rcm: _rseed),
    );
    expect(old.notes.single.rseed, isNull);
    expect(old.notes.single.rcm, _rseed);
    final spend = IronwoodBuildSpendNote.fromScannedNote(
      old.notes.single,
      anchorHex: old.anchor,
    );
    expect(spend.toRequestJson(), containsPair('rcm', _rseed));
    expect(spend.toRequestJson().containsKey('rseed'), isFalse);
    // A note with neither cannot be rebuilt.
    await expectLater(
      acquireNativeSpendMaterial(
        wallet: wallet,
        request: request(),
        source: _ChunkSource(pool: 'sapling'),
      ),
      throwsA(
        isA<ZcashModelException>().having(
          (e) => e.message,
          'message',
          contains('note reconstruction fields'),
        ),
      ),
    );
    // A request names one pool.
    expect(
      () => ZcashSpendMaterialRequest.forPool(
        pool: 'ironwood',
        accountFingerprint: wallet.accountFingerprint,
        notes: wallet.sapling.notes,
        anchorHeight: 25,
      ),
      throwsA(isA<ZcashModelException>()),
    );
  });

  test('an old note is witnessed to the end of its subtree and completed '
      'from the roots of the later ones', () async {
    final wallet = _restoredWallet(pool: 'sapling');
    ZcashSpendMaterialRequest request() => ZcashSpendMaterialRequest.forPool(
      pool: 'sapling',
      accountFingerprint: wallet.accountFingerprint,
      notes: wallet.sapling.notes,
      anchorHeight: 40,
    );

    // The note's subtree was completed by block 22, far below the anchor.
    final source = _SubtreeSource(completedAt: 22);
    final progress = <(int, int)>[];
    final material = await acquireNativeSpendMaterial(
      wallet: wallet,
      request: request(),
      source: source,
      chunkBlocks: 2,
      onProgress: (done, total) => progress.add((done, total)),
    );
    // The blocks of the subtree, then the anchor block, and that once more
    // to see that it did not change.
    expect(source.ranges, [(20, 21), (22, 22), (40, 40), (40, 40)]);
    expect(progress, [(2, 3), (3, 3)]);
    final boundary = source.boundaries.single;
    expect(boundary.subtreeRoots!.toJson(), {
      'sapling': [_SubtreeSource.subtreeRoot],
    });
    expect(boundary.trackedWitnesses!.sapling, {'$_tx:0': '16'});
    expect(boundary.priorSaplingFrontier, 'frontier');
    expect(material.notes.single.witness, _SubtreeSource.completed);
    expect(material.anchor, _ChunkSource._root);
    expect(material.anchorHeight, 40);

    // An anchor less than a piece beyond the subtree: every block is read,
    // and nothing is completed.
    final near = _SubtreeSource(completedAt: 38);
    final linear = await acquireNativeSpendMaterial(
      wallet: wallet,
      request: request(),
      source: near,
      chunkBlocks: 10,
    );
    expect(near.ranges, [(20, 29), (30, 39), (40, 40), (40, 40)]);
    expect(near.boundaries.single.subtreeRoots, isNull);
    expect(linear.notes.single.witness, '28');

    // So it is when the subtree is not complete at the anchor, and when the
    // server has no subtree roots.
    for (final other in [
      _SubtreeSource(completedAt: 41),
      _SubtreeSource(completedAt: 22, fails: true),
    ]) {
      await acquireNativeSpendMaterial(
        wallet: wallet,
        request: request(),
        source: other,
        chunkBlocks: 10,
      );
      expect(other.ranges.first, (20, 29));
      expect(other.boundaries.single.subtreeRoots, isNull);
    }

    // A scan that does not return the completed witness is refused.
    await expectLater(
      acquireNativeSpendMaterial(
        wallet: wallet,
        request: request(),
        source: _SubtreeSource(completedAt: 22, completes: false),
        chunkBlocks: 2,
      ),
      throwsA(
        isA<ZcashModelException>().having(
          (e) => e.message,
          'message',
          contains('did not complete the witnesses'),
        ),
      ),
    );
  });

  ZcashSpendMaterialRequest requestFor(ZcashWalletSyncState wallet) =>
      ZcashSpendMaterialRequest.ironwood(
        accountFingerprint: wallet.accountFingerprint,
        notes: wallet.ironwood.notes,
        anchorHeight: 25,
      );

  test(
    'restore then reacquire returns exact ephemeral Ironwood material',
    () async {
      final wallet = _restoredWallet();
      final serializedBefore = wallet.toJson().toString();
      final source = _FakeSource();

      final material = await acquireNativeSpendMaterial(
        wallet: wallet,
        request: requestFor(wallet),
        source: source,
      );

      expect(source.ranges, [(20, 25), (25, 25)]);
      expect(source.treeStates, [19, 25, 25]);
      expect(source.envelope!.includeOrchardWitnesses, isTrue);
      expect(source.envelope!.watchedNullifiers!.ironwood, [_nullifier]);
      expect(material.anchorHeight, 25);
      expect(material.anchorBlockHash, _hashHex(25));
      expect(material.notes.single.witness, 'aa');
      expect(material.notes.single.value, 50000);
      expect(wallet.toJson().toString(), serializedBefore);
      expect(wallet.toJson().toString(), isNot(contains('aa')));
      expect(material.toString(), isNot(contains('aa')));
      expect(material.toString(), isNot(contains(_nullifier)));
    },
  );

  test(
    'rejects a request for another account before reading the chain',
    () async {
      final wallet = _restoredWallet();
      final source = _FakeSource();
      final request = ZcashSpendMaterialRequest.ironwood(
        accountFingerprint: 'another-account',
        notes: wallet.ironwood.notes,
        anchorHeight: 25,
      );

      await expectLater(
        acquireNativeSpendMaterial(
          wallet: wallet,
          request: request,
          source: source,
        ),
        throwsA(isA<ZcashModelException>()),
      );
      expect(source.ranges, isEmpty);
    },
  );

  test('rejects a reacquired note whose durable identity changed', () async {
    final wallet = _restoredWallet();

    await expectLater(
      acquireNativeSpendMaterial(
        wallet: wallet,
        request: requestFor(wallet),
        source: _FakeSource(reacquiredValue: 49999),
      ),
      throwsA(
        isA<ZcashModelException>().having(
          (e) => e.message,
          'message',
          contains('identity'),
        ),
      ),
    );
  });

  test(
    'fails closed when the anchor block changes during acquisition',
    () async {
      final wallet = _restoredWallet();

      await expectLater(
        acquireNativeSpendMaterial(
          wallet: wallet,
          request: requestFor(wallet),
          source: _FakeSource(reorgOnRecheck: true),
        ),
        throwsA(isA<ZcashChainReorgException>()),
      );
    },
  );

  test(
    'fails closed when the anchor tree changes during acquisition',
    () async {
      final wallet = _restoredWallet();

      await expectLater(
        acquireNativeSpendMaterial(
          wallet: wallet,
          request: requestFor(wallet),
          source: _FakeSource(treeReorgOnRecheck: true),
        ),
        throwsA(isA<ZcashChainReorgException>()),
      );
    },
  );

  test('rejects a scan root that is not the exact anchor tree root', () async {
    final wallet = _restoredWallet();

    await expectLater(
      acquireNativeSpendMaterial(
        wallet: wallet,
        request: requestFor(wallet),
        source: _FakeSource(
          boundaryAnchor:
              'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc',
        ),
      ),
      throwsA(
        isA<ZcashModelException>().having(
          (error) => error.message,
          'message',
          contains('anchor root'),
        ),
      ),
    );
  });
}

import 'package:fixnum/fixnum.dart';
import 'package:test/test.dart';
import 'package:zcash/zcash.dart';

List<int> _bytes(int value) => List<int>.filled(32, value);

void main() {
  test('joins a lightwalletd UTXO to its canonical coinbase transaction', () {
    final transaction = CompactTx()
      ..index = Int64.ZERO
      ..txid = _bytes(0x11)
      ..vout.add(
        TxOut()
          ..value = Int64(125000)
          ..scriptPubKey = [0x51],
      );
    final block = CompactBlock()
      ..height = Int64(90)
      ..hash = _bytes(0x33)
      ..time = 1700000000
      ..vtx.add(transaction);
    final reply = GetAddressUtxosReply()
      ..address = 'tmDefaultAccountAddress'
      ..txid = _bytes(0x11)
      ..index = 0
      ..script = [0x51]
      ..valueZat = Int64(125000)
      ..height = Int64(90);

    final refresh = buildTransparentRefreshFromLightwalletd(
      network: ZcashAddressNetwork.regtest,
      accountFingerprint: 'account-fingerprint',
      queriedAddresses: const ['tmDefaultAccountAddress'],
      chainHeight: 90,
      blocks: [block],
      replies: [reply],
    );

    expect(refresh.chainTipHash, '33' * 32);
    expect(refresh.canonicalBlockHashes, {90: '33' * 32});
    expect(refresh.unspentOutputs, hasLength(1));
    final output = refresh.unspentOutputs.single;
    expect(output.protocolTxid, '11' * 32);
    expect(output.outputIndex, 0);
    expect(output.scriptHex, '51');
    expect(output.valueZatoshis, 125000);
    expect(output.blockTime, 1700000000);
    expect(output.isCoinbase, isTrue);
  });

  test(
    'fetches a complete account snapshot through bounded adapter seams',
    () async {
      final account = ZcashAccountMetadata(
        network: ZcashAddressNetwork.regtest,
        accountIndex: 0,
        ufvk: 'uview-regtest',
        transparentAccountXpub: 'xpub',
        receivers: const ZcashAccountReceiverSet(
          orchard: true,
          sapling: true,
          transparent: true,
          p2pkh: true,
          p2sh: false,
          unknown: 0,
          total: 3,
        ),
        receiverKinds: const [],
      );
      final state = ZcashTransparentState.fromAccount(
        account: account,
        viewingKeys: const ZcashViewingKeys(
          network: ZcashAddressNetwork.regtest,
          accountIndex: 0,
          transparent: ZcashTransparentViewingKeys(
            available: true,
            defaultExternalAddress: 'tmDefaultAccountAddress',
            defaultExternalIndex: 0,
          ),
          sapling: ZcashSaplingViewingKey(available: true),
          orchard: ZcashOrchardViewingKey(available: true),
        ),
      );
      final transaction = CompactTx()
        ..index = Int64.ONE
        ..txid = _bytes(0x11);
      final block = CompactBlock()
        ..height = Int64(90)
        ..hash = _bytes(0x33)
        ..vtx.add(transaction);
      final reply = GetAddressUtxosReply()
        ..address = 'tmDefaultAccountAddress'
        ..txid = _bytes(0x11)
        ..index = 0
        ..script = [0x51]
        ..valueZat = Int64(125000)
        ..height = Int64(90);
      final requestedHeights = <int>[];

      final refresh = await fetchTransparentRefresh(
        state: state,
        latestBlock: () async => BlockID()..height = Int64(90),
        fetchUtxos: (addresses) async {
          expect(addresses, ['tmDefaultAccountAddress']);
          return [reply];
        },
        fetchBlockAtHeight: (height) async {
          requestedHeights.add(height);
          return block;
        },
        fetchRange: (start, end) async => throw StateError(
          'an initial snapshot only needs blocks containing current outputs',
        ),
      );

      expect(requestedHeights, [90]);
      expect(refresh.unspentOutputs.single.isCoinbase, isFalse);
      state.applyRefresh(refresh);
      expect(state.coinSet.spendableZatoshis, 125000);

      // Three thousand blocks later the output was spent, at block 1500.
      // The blocks since the last refresh are read a range at a time until
      // its spend is found, and only the ones the refresh is built from are
      // kept.
      CompactBlock later(int height) => CompactBlock()
        ..height = Int64(height)
        ..hash = _bytes(height % 251);
      final spending = later(1500)
        ..time = 1700000000
        ..vtx.add(
          CompactTx()
            ..index = Int64.ONE
            ..txid = _bytes(0x22)
            ..fee = 1000
            ..vin.add(
              CompactTxIn()
                ..prevoutTxid = _bytes(0x11)
                ..prevoutIndex = 0,
            ),
        );
      final ranges = <(int, int)>[];

      // When the history of its address already holds that spend, no block
      // between is read.
      requestedHeights.clear();
      final known = await fetchTransparentRefresh(
        state: state,
        latestBlock: () async => BlockID()..height = Int64(3090),
        fetchUtxos: (_) async => const [],
        fetchBlockAtHeight: (height) async {
          requestedHeights.add(height);
          return height == 90 ? block : later(height);
        },
        fetchRange: (start, end) async {
          ranges.add((start, end));
          return [
            for (var height = start; height <= end; height++) later(height),
          ];
        },
        knownSpentOutpoints: {'${'11' * 32}:0'},
      );
      expect(ranges, isEmpty);
      expect(requestedHeights, [90, 3090]);
      expect(known.observedSpends, isEmpty);

      requestedHeights.clear();
      final second = await fetchTransparentRefresh(
        state: state,
        latestBlock: () async => BlockID()..height = Int64(3090),
        fetchUtxos: (_) async => const [],
        fetchBlockAtHeight: (height) async {
          requestedHeights.add(height);
          return height == 90 ? block : later(height);
        },
        fetchRange: (start, end) async {
          ranges.add((start, end));
          return [
            for (var height = start; height <= end; height++)
              height == 1500 ? spending : later(height),
          ];
        },
      );

      // The range after the spend is not read: the tip is read alone.
      expect(ranges, [(91, 1090), (1091, 2090)]);
      expect(requestedHeights, [90, 3090]);
      expect(second.chainHeight, 3090);
      final spend = second.observedSpends.single;
      expect(spend.spentHeight, 1500);
      expect(spend.spentOutpoint, '${'11' * 32}:0');
      expect(spend.feeZatoshis, 1000);
      // The hashes of the tip, of the last refresh, and of the spend.
      expect(second.canonicalBlockHashes.keys.toSet(), {90, 1500, 3090});
      state.applyRefresh(second);
      expect(state.coinSet.spendableZatoshis, 0);

      // With no output that the node no longer has, the blocks since the
      // last refresh are not read at all.
      ranges.clear();
      requestedHeights.clear();
      final third = await fetchTransparentRefresh(
        state: state,
        latestBlock: () async => BlockID()..height = Int64(9000),
        fetchUtxos: (_) async => const [],
        fetchBlockAtHeight: (height) async {
          requestedHeights.add(height);
          return later(height);
        },
        fetchRange: (start, end) async {
          ranges.add((start, end));
          return [
            for (var height = start; height <= end; height++) later(height),
          ];
        },
      );
      expect(ranges, isEmpty);
      expect(requestedHeights, [3090, 9000]);
      state.applyRefresh(third);
      expect(state.refreshedThroughHeight, 9000);
    },
  );

  test('extracts exact spend metadata and preserves unknown fields', () {
    final spending = CompactTx()
      ..index = Int64.ONE
      ..txid = _bytes(0x66)
      ..vin.add(
        CompactTxIn()
          ..prevoutTxid = _bytes(0x11)
          ..prevoutIndex = 2,
      );
    final block = CompactBlock()
      ..height = Int64(101)
      ..hash = _bytes(0x55)
      ..vtx.add(spending);

    final refresh = buildTransparentRefreshFromLightwalletd(
      network: ZcashAddressNetwork.regtest,
      accountFingerprint: 'account-fingerprint',
      queriedAddresses: const ['tmDefaultAccountAddress'],
      chainHeight: 101,
      blocks: [block],
      replies: const [],
      trackedOutpoints: {'${'11' * 32}:2'},
    );

    expect(refresh.observedSpends, hasLength(1));
    final spend = refresh.observedSpends.single;
    expect(spend.spentOutpoint, '${'11' * 32}:2');
    expect(spend.spendingProtocolTxid, '66' * 32);
    expect(spend.spentHeight, 101);
    expect(spend.blockHash, '55' * 32);
    expect(spend.blockTime, isNull);
    expect(spend.feeZatoshis, isNull);
  });
}

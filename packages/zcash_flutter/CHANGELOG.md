## Unreleased

- `readNativeNoteMemo` no longer aborts the process when asked for a Sapling
  output whose value is above the most a transaction can hold, which only a
  forged transaction has: the value check panicked across the FFI boundary.
  Such an output, in any pool, is now left out, by `readNativeTransactionMemos`
  as well.
- `readNativeTransactionMemos` reads every output of a transaction that a
  key opens, with its memo, from one decryption of the transaction.
  `readNativeNoteMemo` decrypts the whole transaction to read one output.
- A payment to an Ironwood address is encrypted to the external outgoing
  viewing key of the account the request's seed derives when it names no
  key of its own, as a Sapling payment is, so a wallet restored from its
  seed reads what it paid and the memo with it. A request without a seed,
  which spends only transparent coins, still gives its payment no key.
- `buildNativeZip318Transfer` builds and proves a planned ZIP 318 transfer.
  `encodeZip318MigrationRequest` takes the regtest NU6.3 activation height:
  without it a regtest transfer was signed for a chain on which NU6.3 never
  activates. `zip318TransferFeeZatoshis` is the fee of a transfer, and
  `Zip318Denominations.decomposeFunded` the denominations one note funds
  when each transfer pays its fee from the change of the one before. A live
  test moves an Orchard note to Ironwood in two such transfers on regtest.
- A scan takes `tracked_witnesses`, witnesses from the scan of the blocks
  before it, and returns them advanced over its own blocks in
  `advanced_witnesses`.
- `acquireNativeSpendMaterial` reads the blocks from the oldest note to the
  anchor in pieces (`chunkBlocks`, 1000 by default) and carries the witnesses
  from one to the next, so that spending an old note no longer holds every
  block since it in memory. It reports progress, takes notes of the Sapling
  and Orchard pools as well (`ZcashSpendMaterialRequest.forPool`), and returns
  the roots of the other shielded trees at the anchor.
- A Sapling-funded payment that leaves no Sapling change is accepted: the
  check of the built transaction expected no Sapling outputs, and the builder
  pads them to two.
- `acquireNativeSpendMaterial` reads the blocks of an old note only to the
  end of the note's own subtree of 2^16 leaves when the source reports
  subtree roots (`ZcashSubtreeRootSource`, which the lightwalletd source
  is). A scan of no blocks takes `subtree_roots`, checks them against the
  tree it starts from, and completes the tracked witnesses with them.
- A Sapling note from before ZIP 212 can be moved to Ironwood. Such a note
  has no rseed: the scan exports its commitment randomness as `rcm`, and the
  Ironwood builder rebuilds the note from it.
- Build host, Android and iOS native assets with a validated production-wallet
  Cargo feature profile, and expose a runtime capability assertion for apps.
- Allow `code_assets` 1.2.1 through 2.x so applications can resolve
  `zcash_flutter` alongside native packages that have not moved to 2.x. The
  build hook only uses APIs available in 1.2.1.

## 0.0.3

- Moved the build hook dependencies to `hooks: ^2.2.0` and
  `code_assets: ^2.0.0` (from `^1.0.2` and `^1.0.0`). An app can now depend on
  this package together with `tract_flutter`, whose `tract` dependency needs
  `hooks` 2; with 0.0.2 pub could not resolve the two together. The build hook
  in `hook/build.dart` needed no source change.

## 0.0.2

- Removed the `zcash_tool` executable. It continues as the unpublished
  `zcash_cli` package in the repository.
- Added the Flutter example app and device check under `example/`.

## 0.0.1

First release, continuing the unpublished `zcash_ffi` package under its new
name.

- `dart:ffi` bindings to the bundled `zcash-ffi` crate: BIP 39 mnemonics, key
  derivation, address parsing, mining helpers, compact-block scanning, note
  memos and compiled-capability reporting.
- Transparent, Sapling, Orchard and Ironwood transaction building, shielding
  and broadcast behind the crate's feature flags.
- Native wallet sync from lightwalletd.
- A build hook that compiles the crate with cargo as a code asset for the
  host, Android and iOS. `ZCASH_FFI_MANIFEST_DIR` overrides the crate,
  `ZCASH_FFI_CARGO_PROFILE` selects `release` or `debug`, and `ZCASH_FFI_LIB`
  overrides the library at runtime.
- The `zcash_tool` CLI.

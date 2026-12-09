import 'dart:convert';

import 'package:zcash/zcash.dart';

import 'address_utils.dart';
import 'native_result.dart';
import 'zcash_ffi_bindings.dart';

/// [minedHeight] selects ZIP 212 enforcement; supply it for mined txs.
ZcashNoteMemo? readNativeNoteMemo({
  required ZcashNetwork network,
  required String transactionHex,
  required ZcashMemoPool pool,
  required int outputIndex,
  required String ufvk,
  int? minedHeight,
  int? regtestNu63ActivationHeight,
  ZcashFfiBindings? bindings,
}) {
  if (outputIndex < 0) {
    throw ArgumentError.value(
      outputIndex,
      'outputIndex',
      'must be a non-negative index into the pool\'s own bundle',
    );
  }
  final ffi = bindings ?? ZcashFfiBindings.instance;
  final request = jsonEncode({
    'memo_read_version': 1,
    'network': network.ffiLabel,
    'transaction': transactionHex,
    'pool': pool.jsonValue,
    'output_index': outputIndex,
    'ufvk': ufvk,
    'mined_height': ?minedHeight,
    'regtest_nu63_activation_height': ?regtestNu63ActivationHeight,
  });
  final json = parseNativeJsonObject(
    ffi.readNoteMemo(request),
    context: 'read_note_memo',
    redactSensitive: [ufvk],
  );
  return ZcashNoteMemo.fromJson(json);
}

/// Every output of the transaction that [ufvk] opens, with its memo, from one
/// decryption of it: those paid to the key's account, its change among them,
/// and its payments to others, which are encrypted to its outgoing viewing
/// keys. The Sapling outputs come first, then the Orchard and the Ironwood
/// actions, each pool's in the order of the transaction. Reading each output
/// with [readNativeNoteMemo] decrypts the whole transaction each time.
///
/// An output whose value is above the most a transaction can hold is in no
/// valid transaction, and is left out, here and by [readNativeNoteMemo].
///
/// [minedHeight] selects ZIP 212 enforcement; supply it for mined txs.
List<ZcashNoteMemo> readNativeTransactionMemos({
  required ZcashNetwork network,
  required String transactionHex,
  required String ufvk,
  int? minedHeight,
  int? regtestNu63ActivationHeight,
  ZcashFfiBindings? bindings,
}) {
  const context = 'read_transaction_memos';
  final ffi = bindings ?? ZcashFfiBindings.instance;
  final request = jsonEncode({
    'memo_read_version': 1,
    'network': network.ffiLabel,
    'transaction': transactionHex,
    'ufvk': ufvk,
    'mined_height': ?minedHeight,
    'regtest_nu63_activation_height': ?regtestNu63ActivationHeight,
  });
  final json = parseNativeJsonObject(
    ffi.readTransactionMemos(request),
    context: context,
    redactSensitive: [ufvk],
  );
  final outputs = json['outputs'];
  if (outputs is! List) {
    throw ZcashModelException('$context returned no outputs');
  }
  return [
    for (final output in outputs)
      if (output is Map<String, Object?>)
        ZcashNoteMemo.fromJson(output, context: context) ??
            (throw ZcashModelException('$context returned an unread output'))
      else
        throw ZcashModelException('$context returned a malformed output'),
  ];
}

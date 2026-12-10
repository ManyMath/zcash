import 'spend.dart';

/// What ZIP 317 charges a note-preparation transaction of ZIP 318: its 16
/// Orchard actions, at 5000 zatoshis each.
const int zip318PreparationFeeZatoshis = 80000;

/// The Orchard actions of every note-preparation transaction.
const int zip318PreparationActions = 16;

/// A note a preparation transaction spends: a note of the wallet, by its
/// index in the values the plan was drawn from, or an output of a
/// transaction of an earlier layer.
class Zip318PlannedInput {
  const Zip318PlannedInput.wallet({
    required int this.walletIndex,
    required this.valueZatoshis,
  }) : layer = null,
       transaction = null,
       output = null;

  const Zip318PlannedInput.prior({
    required int this.layer,
    required int this.transaction,
    required int this.output,
    required this.valueZatoshis,
  }) : walletIndex = null;

  factory Zip318PlannedInput.fromJson(Map<String, Object?> json) {
    final value = _int(json, 'value_zatoshis');
    if (json.containsKey('wallet')) {
      return Zip318PlannedInput.wallet(
        walletIndex: _int(json, 'wallet'),
        valueZatoshis: value,
      );
    }
    return Zip318PlannedInput.prior(
      layer: _int(json, 'layer'),
      transaction: _int(json, 'transaction'),
      output: _int(json, 'output'),
      valueZatoshis: value,
    );
  }

  final int? walletIndex;
  final int? layer;
  final int? transaction;
  final int? output;
  final int valueZatoshis;

  bool get isWallet => walletIndex != null;
}

enum Zip318PreparationOutputKind {
  /// A note of a transfer's amount and fee, which the transfer spends.
  funding,

  /// A note a later layer spends.
  intermediate,

  /// What is left in Orchard.
  change,
}

class Zip318PlannedOutput {
  const Zip318PlannedOutput({required this.kind, required this.valueZatoshis});

  factory Zip318PlannedOutput.fromJson(Map<String, Object?> json) =>
      Zip318PlannedOutput(
        kind: switch (json['kind']) {
          'funding' => Zip318PreparationOutputKind.funding,
          'intermediate' => Zip318PreparationOutputKind.intermediate,
          'change' => Zip318PreparationOutputKind.change,
          final other => throw ZcashModelException(
            'unknown kind of preparation output: $other',
          ),
        },
        valueZatoshis: _int(json, 'value_zatoshis'),
      );

  final Zip318PreparationOutputKind kind;
  final int valueZatoshis;
}

/// One note-preparation transaction of a plan: a send to the wallet's own
/// internal Orchard address, which a layer after the first can make only
/// once the layer before it is mined.
class Zip318PlannedPreparation {
  const Zip318PlannedPreparation({
    required this.layer,
    required this.index,
    required this.broadcastHeight,
    required this.expiryHeight,
    required this.inputs,
    required this.outputs,
  });

  final int layer;
  final int index;
  final int broadcastHeight;
  final int expiryHeight;
  final List<Zip318PlannedInput> inputs;
  final List<Zip318PlannedOutput> outputs;
}

/// One transfer of a plan: its amount, the note it spends (the amount and
/// the transfer fee), and when it is sent.
class Zip318PlannedTransfer {
  const Zip318PlannedTransfer({
    required this.denominationZatoshis,
    required this.fundingZatoshis,
    required this.broadcastHeight,
    required this.expiryHeight,
  });

  factory Zip318PlannedTransfer.fromJson(Map<String, Object?> json) =>
      Zip318PlannedTransfer(
        denominationZatoshis: _int(json, 'denomination_zatoshis'),
        fundingZatoshis: _int(json, 'funding_zatoshis'),
        broadcastHeight: _int(json, 'broadcast_height'),
        expiryHeight: _int(json, 'expiry_height'),
      );

  final int denominationZatoshis;
  final int fundingZatoshis;
  final int broadcastHeight;
  final int expiryHeight;

  int get feeZatoshis => fundingZatoshis - denominationZatoshis;
}

/// A migration of Orchard funds to Ironwood as ZIP 318 plans it, drawn by
/// the reference engine: the preparation transactions that split the notes
/// into one funding note for each transfer, and the transfers, shuffled and
/// spaced by random delays.
class Zip318MigrationPlan {
  const Zip318MigrationPlan({
    required this.transfers,
    required this.preparations,
    required this.directFunding,
    required this.residualZatoshis,
    required this.transferFeeZatoshis,
    required this.preparationFeeZatoshis,
    required this.migratedZatoshis,
  });

  factory Zip318MigrationPlan.fromJson(Map<String, Object?> json) {
    final layers = json['preparation'];
    if (layers is! List) {
      throw ZcashModelException('a migration plan has no preparation layers');
    }
    final preparations = <Zip318PlannedPreparation>[];
    for (var layer = 0; layer < layers.length; layer++) {
      final transactions = layers[layer];
      if (transactions is! List) {
        throw ZcashModelException('a preparation layer is not a list');
      }
      for (var index = 0; index < transactions.length; index++) {
        final tx = _map(transactions[index]);
        preparations.add(
          Zip318PlannedPreparation(
            layer: layer,
            index: index,
            broadcastHeight: _int(tx, 'broadcast_height'),
            expiryHeight: _int(tx, 'expiry_height'),
            inputs: [
              for (final input in _list(tx, 'inputs'))
                Zip318PlannedInput.fromJson(_map(input)),
            ],
            outputs: [
              for (final output in _list(tx, 'outputs'))
                Zip318PlannedOutput.fromJson(_map(output)),
            ],
          ),
        );
      }
    }
    return Zip318MigrationPlan(
      transfers: [
        for (final transfer in _list(json, 'transfers'))
          Zip318PlannedTransfer.fromJson(_map(transfer)),
      ],
      preparations: preparations,
      directFunding: [
        for (final entry in _list(json, 'direct_funding'))
          _int(_map(entry), 'wallet'),
      ],
      residualZatoshis: _int(json, 'residual_zatoshis'),
      transferFeeZatoshis: _int(json, 'transfer_fee_zatoshis'),
      preparationFeeZatoshis: _int(json, 'preparation_fee_zatoshis'),
      migratedZatoshis: _int(json, 'migrated_zatoshis'),
    );
  }

  final List<Zip318PlannedTransfer> transfers;

  /// In layer order, then by index in the layer.
  final List<Zip318PlannedPreparation> preparations;

  /// The wallet notes, by index, that already hold a transfer's amount and
  /// fee: the transfer spends them as they are.
  final List<int> directFunding;

  /// What stays in Orchard: the change of the preparation.
  final int residualZatoshis;

  final int transferFeeZatoshis;

  /// The fees of every preparation transaction together.
  final int preparationFeeZatoshis;

  /// What the transfers move to Ironwood together.
  final int migratedZatoshis;

  int get totalFeeZatoshis =>
      preparationFeeZatoshis + transfers.length * transferFeeZatoshis;
}

int _int(Map<String, Object?> json, String field) {
  final value = json[field];
  if (value is! int || value < 0) {
    throw ZcashModelException('$field must be a non-negative integer');
  }
  return value;
}

List<Object?> _list(Map<String, Object?> json, String field) {
  final value = json[field];
  if (value is! List) throw ZcashModelException('$field must be a list');
  return value;
}

Map<String, Object?> _map(Object? value) {
  if (value is! Map) throw ZcashModelException('expected a JSON object');
  return value.cast<String, Object?>();
}

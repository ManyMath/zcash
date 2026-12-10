import 'package:test/test.dart';
import 'package:zcash/zcash.dart';

void main() {
  Map<String, Object?> planJson() => {
    'transfers': [
      {
        'denomination_zatoshis': 200000000,
        'funding_zatoshis': 200015000,
        'broadcast_height': 1100,
        'expiry_height': 69120,
      },
      {
        'denomination_zatoshis': 50000000,
        'funding_zatoshis': 50015000,
        'broadcast_height': 1050,
        'expiry_height': 69120,
      },
    ],
    'preparation': [
      [
        {
          'broadcast_height': 1010,
          'expiry_height': 69120,
          'inputs': [
            {'wallet': 1, 'value_zatoshis': 300000000},
          ],
          'outputs': [
            {'kind': 'funding', 'value_zatoshis': 200015000},
            {'kind': 'intermediate', 'value_zatoshis': 99905000},
          ],
        },
      ],
      [
        {
          'broadcast_height': 1040,
          'expiry_height': 69120,
          'inputs': [
            {
              'layer': 0,
              'transaction': 0,
              'output': 1,
              'value_zatoshis': 99905000,
            },
          ],
          'outputs': [
            {'kind': 'funding', 'value_zatoshis': 50015000},
            {'kind': 'change', 'value_zatoshis': 49810000},
          ],
        },
      ],
    ],
    'direct_funding': <Object?>[],
    'residual_zatoshis': 49810000,
    'transfer_fee_zatoshis': 15000,
    'preparation_fee_zatoshis': 160000,
    'migrated_zatoshis': 250000000,
  };

  test('a plan reads its layers in order, with their inputs and outputs', () {
    final plan = Zip318MigrationPlan.fromJson(planJson());
    expect(plan.transfers.map((t) => t.denominationZatoshis), [
      200000000,
      50000000,
    ]);
    expect(plan.transfers.first.feeZatoshis, 15000);
    expect(plan.preparations.map((p) => (p.layer, p.index)), [(0, 0), (1, 0)]);
    final first = plan.preparations.first;
    expect(first.inputs.single.isWallet, isTrue);
    expect(first.inputs.single.walletIndex, 1);
    expect(first.outputs.map((o) => o.kind), [
      Zip318PreparationOutputKind.funding,
      Zip318PreparationOutputKind.intermediate,
    ]);
    final prior = plan.preparations.last.inputs.single;
    expect(prior.isWallet, isFalse);
    expect((prior.layer, prior.transaction, prior.output), (0, 0, 1));
    expect(plan.totalFeeZatoshis, 160000 + 2 * 15000);
    expect(plan.residualZatoshis, 49810000);
  });

  test('a plan with an output of an unknown kind is refused', () {
    final json = planJson();
    ((((json['preparation']! as List).first as List).first as Map)['outputs']
            as List)
        .first = {
      'kind': 'other',
      'value_zatoshis': 1,
    };
    expect(
      () => Zip318MigrationPlan.fromJson(json),
      throwsA(isA<ZcashModelException>()),
    );
  });

  test('a preparation costs the fee of its 16 Orchard actions', () {
    expect(zip318PreparationFeeZatoshis, 16 * 5000);
    expect(zip318PreparationActions, 16);
  });
}

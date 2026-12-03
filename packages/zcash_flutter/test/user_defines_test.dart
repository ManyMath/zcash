@TestOn('vm')
library;

import 'package:test/test.dart';

import 'package:zcash_flutter/src/hook/user_defines.dart';

void main() {
  test('an absent user-define takes its default', () {
    expect(boolUserDefine('enabled', null, absent: true), isTrue);
    expect(boolUserDefine('enabled', null, absent: false), isFalse);
  });

  test('accepts YAML bools and their string forms', () {
    expect(boolUserDefine('enabled', true, absent: false), isTrue);
    expect(boolUserDefine('enabled', 'true', absent: false), isTrue);
    expect(boolUserDefine('enabled', false, absent: true), isFalse);
    expect(boolUserDefine('enabled', 'false', absent: true), isFalse);
  });

  test('rejects anything else instead of guessing', () {
    expect(
      () => boolUserDefine('enabled', 'no', absent: true),
      throwsArgumentError,
    );
    expect(
      () => boolUserDefine('enabled', 0, absent: true),
      throwsArgumentError,
    );
  });
}

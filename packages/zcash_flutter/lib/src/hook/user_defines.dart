/// Reads a bool from `hooks.user_defines.zcash_flutter` in the application's
/// pubspec. YAML gives a bool; a string form is accepted for values passed
/// through tooling that stringifies them.
bool boolUserDefine(String key, Object? value, {required bool absent}) =>
    switch (value) {
      null => absent,
      false || 'false' => false,
      true || 'true' => true,
      _ => throw ArgumentError(
        'zcash_flutter: user-define "$key" must be true or false, not '
        '"$value".',
      ),
    };

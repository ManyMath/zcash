//
//  Generated code. Do not modify.
//  source: service.proto
//
// @dart = 3.3

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_final_fields
// ignore_for_file: unnecessary_import, unnecessary_this, unused_import

import 'dart:core' as $core;

import 'package:protobuf/protobuf.dart' as $pb;

/// An identifier for a Zcash value pool.
class PoolType extends $pb.ProtobufEnum {
  static const PoolType POOL_TYPE_INVALID =
      PoolType._(0, _omitEnumNames ? '' : 'POOL_TYPE_INVALID');
  static const PoolType TRANSPARENT =
      PoolType._(1, _omitEnumNames ? '' : 'TRANSPARENT');
  static const PoolType SAPLING =
      PoolType._(2, _omitEnumNames ? '' : 'SAPLING');
  static const PoolType ORCHARD =
      PoolType._(3, _omitEnumNames ? '' : 'ORCHARD');
  static const PoolType IRONWOOD =
      PoolType._(4, _omitEnumNames ? '' : 'IRONWOOD');

  static const $core.List<PoolType> values = <PoolType>[
    POOL_TYPE_INVALID,
    TRANSPARENT,
    SAPLING,
    ORCHARD,
    IRONWOOD,
  ];

  static final $core.Map<$core.int, PoolType> _byValue =
      $pb.ProtobufEnum.initByValue(values);
  static PoolType? valueOf($core.int value) => _byValue[value];

  const PoolType._(super.v, super.n);
}

class ShieldedProtocol extends $pb.ProtobufEnum {
  static const ShieldedProtocol sapling =
      ShieldedProtocol._(0, _omitEnumNames ? '' : 'sapling');
  static const ShieldedProtocol orchard =
      ShieldedProtocol._(1, _omitEnumNames ? '' : 'orchard');
  static const ShieldedProtocol ironwood =
      ShieldedProtocol._(2, _omitEnumNames ? '' : 'ironwood');

  static const $core.List<ShieldedProtocol> values = <ShieldedProtocol>[
    sapling,
    orchard,
    ironwood,
  ];

  static final $core.Map<$core.int, ShieldedProtocol> _byValue =
      $pb.ProtobufEnum.initByValue(values);
  static ShieldedProtocol? valueOf($core.int value) => _byValue[value];

  const ShieldedProtocol._(super.v, super.n);
}

const _omitEnumNames = $core.bool.fromEnvironment('protobuf.omit_enum_names');

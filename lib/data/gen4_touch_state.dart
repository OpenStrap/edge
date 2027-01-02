// The WHOOP 4 touch sensor's state as `decoded_onehz.touch_state` stores it.

import 'dart:typed_data';

import 'package:openstrap_protocol/openstrap_protocol.dart';

/// The stored code of a v24 record's touch state: 0 not touching, 1 touching,
/// 2 undecided. Null when [inner] carries none (see `parseV24Contact`).
///
/// Written out, not `state.index`: the codes are in databases and backups, so
/// a reordered enum in protocol must not change what they mean.
int? gen4TouchStateCode(Uint8List inner) =>
    switch (parseV24Contact(inner)?.state) {
      V24TouchState.notTouching => 0,
      V24TouchState.touching => 1,
      V24TouchState.undecided => 2,
      null => null,
    };

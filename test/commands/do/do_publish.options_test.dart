// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

// The tests of DoPublish are split into parts that run side by side, see
// DoPublishPart in do_publish_suite.dart.
@Timeout(Duration(minutes: 2))
library;

import 'package:test/test.dart';

import 'do_publish_suite.dart';

void main() => doPublishTests(DoPublishPart.publishOptions);

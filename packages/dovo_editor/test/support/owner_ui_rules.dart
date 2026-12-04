// OWNER: UX-01
//
// The kit's owner UI rules (package:dovo_test_support/dovo_test_support.dart) for editor screens: user content is
// exempt, i.e. anything below `EditorContentTextRegion` or the preview's `TextOverlayLayer`
// (ARCH §17.8).

import 'package:dovo_editor/src/editor/contracts/content_text.dart';
import 'package:dovo_test_support/dovo_test_support.dart' as kit;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Widget type names whose subtree is user content (besides `EditorContentTextRegion`).
const Set<String> contentTextHosts = {'TextOverlayLayer'};

bool _isUserContent(Widget widget) => widget is EditorContentTextRegion || contentTextHosts.contains(widget.runtimeType.toString());

/// Fails the test when the current tree breaks an owner UI rule.
void expectOwnerUiRules(WidgetTester tester) => kit.expectOwnerUiRules(tester, isUserContent: _isUserContent);

/// Every owner UI rule violation in the current tree.
List<String> ownerUiViolations(WidgetTester tester) => kit.ownerUiViolations(tester, isUserContent: _isUserContent);

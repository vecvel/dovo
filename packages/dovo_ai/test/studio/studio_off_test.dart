// OWNER: AIS-01

import 'package:dovo_ai/studio.dart';
import 'package:dovo_ai/studio_testing.dart' as testing;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('AiStudioOff is the AiStudioService while AI Studio is off', () {
    const AiStudioService off = AiStudioOff();
    expect(off, const AiStudioOff());
    expect(off.hashCode, const AiStudioOff().hashCode);
    expect(off.toString(), 'AiStudioOff()');
    expect(const testing.AiStudioOff(), off);
  });
}

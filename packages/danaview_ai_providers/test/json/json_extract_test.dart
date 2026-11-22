// OWNER: AIS-08
//
// json_extract (D-51 step 1): fences and leading text are stripped, one trailing comma is tolerated,
// anything else fails with a typed error that never echoes the text.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:test/test.dart';

import '../support/no_network.dart';

Matcher _fails(JsonExtractError e) => throwsA(isA<JsonExtractException>().having((x) => x.error, 'error', e));

void main() {
  installNoNetwork();

  test('plain object', () => expect(extractJsonObject('{"items":[{"id":"c1"}]}'), {'items': [{'id': 'c1'}]}));

  test('code fences with and without a language tag', () {
    expect(extractJsonObject('```json\n{"a":1}\n```'), {'a': 1});
    expect(extractJsonObject('```\n{"a":2}\n```\n'), {'a': 2});
    expect(extractJsonObject('Here you go:\n```json\n{"a":3}\n```\nAnything else?'), {'a': 3});
  });

  test('text before the first { and after its matching } is dropped', () {
    expect(extractJsonObject('Sure! {"a":"b"} Hope that helps.'), {'a': 'b'});
    expect(extractJsonObject('{"a":"has } and { inside","b":"q\\"uote}"} tail {"x":1}'), {'a': 'has } and { inside', 'b': 'q"uote}'});
  });

  test('exactly one trailing comma is tolerated', () {
    expect(extractJsonObject('{"a":1,}'), {'a': 1});
    expect(extractJsonObject('{"items":[1,2,3,\n ]}'), {'items': [1, 2, 3]});
    expect(() => extractJsonObject('{"items":[1,2,],}'), _fails(JsonExtractError.invalid));
    expect(extractJsonObject('{"a":"x,}"}'), {'a': 'x,}'}, reason: 'a comma inside a string is data');
  });

  test('failures are typed and carry no text', () {
    expect(() => extractJsonObject('no json here'), _fails(JsonExtractError.noObject));
    expect(() => extractJsonObject('{"items":[{"id":"c1","text":"cut off'), _fails(JsonExtractError.unterminated));
    expect(() => extractJsonObject("{'a':1}"), _fails(JsonExtractError.invalid));
    expect(() => extractJsonObject('{"a":1 "b":2}'), _fails(JsonExtractError.invalid));
    expect(() => extractJsonObject('[{"a":1}]'), returnsNormally, reason: 'the object inside an array is found');
    try {
      extractJsonObject('{"secret caption": oops}');
      fail('should throw');
    } on JsonExtractException catch (e) {
      expect(e.toString(), isNot(contains('secret')));
    }
  });
}

// OWNER: LNK-02
//
// The Dart side of dovo_downloads: the channel arguments of head, networkCost, start, cancel and
// active, the decoding of the native answers and events (malformed input never throws), and the
// fallbacks when the plugin is missing.

import 'package:dovo_downloads/dovo_downloads.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel(linkDownloadsMethodChannel);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(methods, null));

  test('the calls carry their arguments and decode the answers', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      return switch (call.method) {
        'head' => {'status': 200, 'size': 1048576, 'mime': 'video/mp4'},
        'networkCost' => {'reachable': true, 'expensive': true, 'constrained': false},
        'active' => ['a', 7, 'b'],
        _ => null,
      };
    });
    final plugin = DovoDownloads();
    expect(await plugin.head('https://example.com/a.mp4'),
        const LinkHeadResult(statusCode: 200, sizeBytes: 1048576, mimeType: 'video/mp4'));
    expect(await plugin.networkCost(), const NetworkCost(expensive: true));
    await plugin.start(id: 'x', url: 'https://example.com/a.mp4', destinationPath: '/tmp/x.mp4');
    await plugin.cancel('x');
    expect(await plugin.active(), ['a', 'b']);
    expect(calls.map((c) => c.method), ['head', 'networkCost', 'start', 'cancel', 'active']);
    expect(calls[2].arguments, {'id': 'x', 'url': 'https://example.com/a.mp4', 'destination': '/tmp/x.mp4'});
    expect(calls[3].arguments, {'id': 'x'});
  });

  test('head and networkCost never throw', () async {
    messenger.setMockMethodCallHandler(methods, (call) async => throw PlatformException(code: 'x'));
    final plugin = DovoDownloads();
    expect((await plugin.head('https://example.com/a.mp4')).statusCode, 0);
    expect(await plugin.networkCost(), const NetworkCost());
    messenger.setMockMethodCallHandler(methods, null);
    expect((await plugin.head('https://example.com/a.mp4')).statusCode, 0, reason: 'no plugin');
  });

  test('answers decode with unknowns', () {
    expect(LinkHeadResult.decode({'status': 200, 'size': -1, 'mime': ''}), const LinkHeadResult(statusCode: 200));
    expect(LinkHeadResult.decode('junk'), const LinkHeadResult(statusCode: 0));
    expect(NetworkCost.decode({'reachable': false}), const NetworkCost(reachable: false));
    expect(NetworkCost.decode(null), const NetworkCost());
  });

  test('events decode; malformed events are null', () {
    final p = LinkDownloadEvent.decode({'type': 'progress', 'id': 'a', 'received': 50, 'total': 200}) as LinkDownloadProgress;
    expect(p.id, 'a');
    expect(p.fraction, 0.25);
    final unknown = LinkDownloadEvent.decode({'type': 'progress', 'id': 'a', 'received': 50, 'total': -1}) as LinkDownloadProgress;
    expect(unknown.fraction, isNull);
    expect((LinkDownloadEvent.decode({'type': 'done', 'id': 'a', 'path': '/p'}) as LinkDownloadFinished).path, '/p');
    final f = LinkDownloadEvent.decode({'type': 'failed', 'id': 'a', 'reason': 'server', 'status': 404}) as LinkDownloadFailed;
    expect(f.reason, LinkDownloadFailure.server);
    expect(f.statusCode, 404);
    expect((LinkDownloadEvent.decode({'type': 'failed', 'id': 'a', 'reason': 'disk', 'status': 0}) as LinkDownloadFailed).statusCode, isNull);
    expect(LinkDownloadEvent.decode({'type': 'failed', 'id': 'a', 'reason': '??'}), isA<LinkDownloadFailed>());
    expect(LinkDownloadEvent.decode({'type': 'cancelled', 'id': 'a'}), isA<LinkDownloadCancelled>());
    expect(LinkDownloadEvent.decode({'type': 'done', 'id': 'a'}), isNull);
    expect(LinkDownloadEvent.decode({'type': 'progress'}), isNull);
    expect(LinkDownloadEvent.decode({'type': 'other', 'id': 'a'}), isNull);
    expect(LinkDownloadEvent.decode(3), isNull);
  });

  test('the event stream decodes what the event channel sends', () async {
    const channel = EventChannel(linkDownloadsEventChannel);
    messenger.setMockStreamHandler(
      channel,
      MockStreamHandler.inline(onListen: (args, sink) {
        sink
          ..success({'type': 'progress', 'id': 'a', 'received': 1, 'total': 2})
          ..success('junk')
          ..success({'type': 'done', 'id': 'a', 'path': '/p'})
          ..endOfStream();
      }),
    );
    addTearDown(() => messenger.setMockStreamHandler(channel, null));
    final events = await DovoDownloads().events.toList();
    expect(events, hasLength(2));
    expect(events.last, isA<LinkDownloadFinished>());
  });
}

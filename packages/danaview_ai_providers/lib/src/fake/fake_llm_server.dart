// OWNER: AIS-08
//
// FakeLlmServer: a loopback provider server for tests and the on-device E2E run (AI_STUDIO_PLAN
// §3.10, D-66 `DANAVIEW_AI_FAKE_HOST`). It listens on 127.0.0.1 only, records every hit (method,
// provider host, path, headers, body hash) and answers with scripted replies: JSON or raw bytes
// (optionally gzip), latency, redirects, a dropped connection, a reply that never comes, a body that
// stalls, or a reply held until the test releases it.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// How a scripted reply behaves.
enum FakeReplyMode {
  /// Send status, headers and body.
  respond,

  /// Close the socket without any response after reading the request.
  drop,

  /// Never answer (until the server closes).
  hang,

  /// Send the headers and part of the body, then stall.
  stallBody,
}

/// One scripted reply.
final class FakeReply {
  /// A reply of [status] with [body] bytes.
  FakeReply.bytes(this.status, List<int> body, {Map<String, String> headers = const {}, this.latency = Duration.zero, this.gzip = false, this.gate})
      : body = Uint8List.fromList(body),
        headers = Map.unmodifiable(headers),
        mode = FakeReplyMode.respond;

  /// A JSON reply.
  factory FakeReply.json(int status, Object? json,
          {Map<String, String> headers = const {}, Duration latency = Duration.zero, bool gzip = false, Future<void>? gate}) =>
      FakeReply.bytes(status, utf8.encode(jsonEncode(json)),
          headers: {'content-type': 'application/json', ...headers}, latency: latency, gzip: gzip, gate: gate);

  /// A redirect to [location].
  factory FakeReply.redirect(String location, {int status = 302}) => FakeReply.bytes(status, const [], headers: {'location': location});

  /// A reply in [mode] without a body.
  FakeReply.special(this.mode)
      : status = 200,
        body = Uint8List(0),
        headers = const {},
        latency = Duration.zero,
        gzip = false,
        gate = null;

  /// The status.
  final int status;

  /// The body.
  final Uint8List body;

  /// Extra headers.
  final Map<String, String> headers;

  /// Real-time delay before answering.
  final Duration latency;

  /// Whether to gzip the body (`content-encoding: gzip`).
  final bool gzip;

  /// Answer only after this completes (for cancel-mid-flight tests).
  final Future<void>? gate;

  /// How it behaves.
  final FakeReplyMode mode;
}

/// One request the fake server received.
final class FakeHit {
  FakeHit._(this.method, this.uri, this.providerHost, this.path, this.headers, this.body)
      : sha256 = crypto.sha256.convert(body).toString();

  /// The method.
  final String method;

  /// The full request URI as received.
  final Uri uri;

  /// The provider host the transport meant (the first path segment of a loopback reroute).
  final String providerHost;

  /// The provider path and query (without the host prefix).
  final String path;

  /// Lower-case headers.
  final Map<String, String> headers;

  /// The body.
  final Uint8List body;

  /// Hex SHA-256 of [body].
  final String sha256;

  @override
  String toString() => 'FakeHit($method $providerHost, ${body.length} bytes)';
}

/// A loopback HTTP server that plays scripted provider replies.
final class FakeLlmServer {
  FakeLlmServer._(this._server) {
    _server.listen(_handle);
  }

  /// Starts on 127.0.0.1 at [port] (0 = any free port).
  static Future<FakeLlmServer> start({int port = 0}) async =>
      FakeLlmServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, port));

  final HttpServer _server;
  final List<FakeReply> _queue = [];
  final List<FakeHit> _hits = [];
  final Completer<void> _closing = Completer<void>();
  final StreamController<FakeHit> _hitEvents = StreamController.broadcast();

  /// Answers requests when the queue is empty; null gives a 500.
  FakeReply Function(FakeHit hit)? onRequest;

  /// The port.
  int get port => _server.port;

  /// `127.0.0.1:<port>`, the value of `DANAVIEW_AI_FAKE_HOST`.
  String get authority => '127.0.0.1:$port';

  /// Every request so far.
  List<FakeHit> get hits => List.unmodifiable(_hits);

  /// Each request as it arrives (before it is answered).
  Stream<FakeHit> get hitStream => _hitEvents.stream;

  /// Queues [reply] for the next request.
  void enqueue(FakeReply reply) => _queue.add(reply);

  /// Queues several replies.
  void enqueueAll(Iterable<FakeReply> replies) => _queue.addAll(replies);

  /// Replies not yet used.
  int get queued => _queue.length;

  /// Stops the server and drops open connections.
  Future<void> close() async {
    if (!_closing.isCompleted) _closing.complete();
    await _hitEvents.close();
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final body = await request.fold<BytesBuilder>(BytesBuilder(), (b, chunk) => b..add(chunk)).then((b) => b.takeBytes());
      final segments = request.uri.path.split('/');
      final providerHost = segments.length > 1 ? segments[1] : '';
      final rest = request.uri.path.substring(1 + providerHost.length);
      final path = '${rest.isEmpty ? '/' : rest}${request.uri.hasQuery ? '?${request.uri.query}' : ''}';
      final headers = <String, String>{};
      request.headers.forEach((name, values) => headers[name.toLowerCase()] = values.join(', '));
      final hit = FakeHit._(request.method, request.uri, providerHost, path, headers, body);
      _hits.add(hit);
      if (!_hitEvents.isClosed) _hitEvents.add(hit);
      final reply = _queue.isNotEmpty
          ? _queue.removeAt(0)
          : (onRequest?.call(hit) ?? FakeReply.json(500, {'error': 'no scripted reply'}));
      await _play(request, reply);
    } catch (_) {
      // A client that went away mid-reply is expected in timeout and cancel tests.
    }
  }

  Future<void> _play(HttpRequest request, FakeReply reply) async {
    if (reply.latency > Duration.zero) await Future.any([Future<void>.delayed(reply.latency), _closing.future]);
    if (reply.gate != null) await Future.any([reply.gate!, _closing.future]);
    if (_closing.isCompleted) return;
    switch (reply.mode) {
      case FakeReplyMode.drop:
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      case FakeReplyMode.hang:
        await _closing.future;
        return;
      case FakeReplyMode.stallBody:
        request.response
          ..statusCode = 200
          ..contentLength = 1000
          ..add(utf8.encode('{"partial":'));
        await request.response.flush();
        await _closing.future;
        return;
      case FakeReplyMode.respond:
        final response = request.response..statusCode = reply.status;
        reply.headers.forEach(response.headers.set);
        var bytes = reply.body;
        if (reply.gzip) {
          bytes = Uint8List.fromList(gzip.encode(bytes));
          response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
        }
        response.contentLength = bytes.length;
        response.add(bytes);
        await response.close();
    }
  }
}

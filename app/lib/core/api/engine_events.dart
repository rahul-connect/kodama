import 'dart:async';
import 'dart:convert';

import 'package:web_socket_channel/web_socket_channel.dart';

import 'engine_api.dart';
import 'models.dart';

/// `WS /v1/events` as a stream that survives disconnects. Tests replace it with a fake.
abstract class EngineEvents {
  /// Every event of every job, as the engine sends them (`hello` after each (re)connect).
  Stream<EngineEvent> get stream;

  /// True while the socket is open and authenticated.
  Stream<bool> get connected;

  void close();
}

class WsEngineEvents implements EngineEvents {
  WsEngineEvents(this.connection) {
    _connect();
  }

  final EngineConnection connection;
  final _events = StreamController<EngineEvent>.broadcast();
  final _connected = StreamController<bool>.broadcast();
  WebSocketChannel? _ch;
  StreamSubscription<dynamic>? _sub;
  Timer? _retry;
  bool _closed = false;
  double? _lastTs; // replay what we missed with "since" after a reconnect
  int _attempt = 0;

  @override
  Stream<EngineEvent> get stream => _events.stream;

  @override
  Stream<bool> get connected => _connected.stream;

  Future<void> _connect() async {
    if (_closed) return;
    try {
      final ch = WebSocketChannel.connect(connection.eventsUri);
      await ch.ready;
      if (_closed) {
        ch.sink.close();
        return;
      }
      _ch = ch;
      // The token goes in the first message, never in the URL.
      ch.sink.add(jsonEncode({'token': connection.token, 'since': ?_lastTs}));
      _sub = ch.stream.listen(_onMessage, onDone: _onDown, onError: (_) => _onDown(), cancelOnError: true);
    } catch (_) {
      _onDown();
    }
  }

  void _onMessage(dynamic raw) {
    if (raw is! String) return;
    final Object? j;
    try {
      j = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (j is! Map) return;
    final ev = EngineEvent.fromJson(j.cast<String, dynamic>());
    if (ev.type == 'hello') {
      _attempt = 0;
      _connected.add(true);
    }
    if (ev.ts > (_lastTs ?? 0) && ev.type != 'hello') _lastTs = ev.ts;
    _events.add(ev);
  }

  void _onDown() {
    _sub?.cancel();
    _sub = null;
    _ch = null;
    if (_closed) return;
    _connected.add(false);
    _attempt++;
    final wait = Duration(milliseconds: (500 * _attempt).clamp(500, 5000));
    _retry?.cancel();
    _retry = Timer(wait, _connect);
  }

  @override
  void close() {
    _closed = true;
    _retry?.cancel();
    _sub?.cancel();
    _ch?.sink.close();
    _events.close();
    _connected.close();
  }
}

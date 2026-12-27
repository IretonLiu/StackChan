import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:crypto/crypto.dart';

import 'pet_wire_session.dart';
import 'turn_engine.dart';

/// Temporary in-memory identity. Production enrollment, secure persistence and
/// phone certificate provisioning must be reviewed before real-device use.
class PetIdentity {
  PetIdentity({required this.deviceId, required List<int> tokenSha256})
    : _digest = Uint8List.fromList(tokenSha256) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(deviceId) ||
        _digest.length != 32) {
      throw ArgumentError('Invalid device identity.');
    }
  }
  final String deviceId;
  final Uint8List _digest;
  bool _revoked = false;
  bool get revoked => _revoked;

  bool _accepts(String? authorization) {
    if (_revoked ||
        authorization == null ||
        !authorization.startsWith('Bearer ')) {
      return false;
    }
    final token = authorization.substring(7);
    if (!RegExp(r'^[A-Za-z0-9_-]{32,128}$').hasMatch(token)) return false;
    final actual = sha256.convert(utf8.encode(token)).bytes;
    var difference = 0;
    for (var i = 0; i < 32; i++) {
      difference |= actual[i] ^ _digest[i];
    }
    return difference == 0;
  }
}

/// Experimental one-pet TLS host. It is not started automatically, and is not
/// production-ready. The supplied engine remains owned by the caller.
class PetWssHost {
  PetWssHost._(
    this._server,
    this.identity,
    this.engine,
    this.onActivity,
    this.experimentalLeadWait,
    this.streamStartupBufferMillis,
    this.streamTargetLeadMillis,
  ) {
    _requests = _server.listen((request) {
      unawaited(_handleRequest(request).catchError((Object _) {}));
    }, onError: (_) {});
  }
  final HttpServer _server;
  final PetIdentity identity;
  final PetTurnEngine engine;
  final void Function(String event)? onActivity;
  final bool experimentalLeadWait;
  final int streamStartupBufferMillis;
  final int streamTargetLeadMillis;
  late final StreamSubscription<HttpRequest> _requests;
  WebSocket? _socket;
  PetWireSession? _session;
  bool _claimed = false, _closed = false, _present = false;
  String _deviceState = 'unknown';
  DateTime? _stateReceivedAt;

  int get port => _server.port;
  bool get running => !_closed;
  bool get petConnected => _present && _socket != null && !identity.revoked;
  String get lastDeviceState => _deviceState;
  DateTime? get stateReceivedAt => _stateReceivedAt;
  bool get supportsExpressions =>
      petConnected && (_session?.supportsExpressions ?? false);

  Future<String> requestExpression(String name) async {
    final session = _session;
    if (!petConnected || session == null) return 'unavailable';
    return session.requestExpression(name);
  }

  static Future<PetWssHost> start({
    required InternetAddress address,
    required int port,
    required SecurityContext tls,
    required PetIdentity identity,
    PetTurnEngine engine = const UnavailableTurnEngine(),
    void Function(String)? onActivity,
    bool experimentalLeadWait = const bool.fromEnvironment(
      'KIWI_EXPERIMENTAL_STREAM_LEAD_WAIT',
      defaultValue: true,
    ),
    int streamStartupBufferMillis = const int.fromEnvironment(
      'KIWI_TTS_STARTUP_BUFFER_MS',
      defaultValue: 400,
    ),
    int streamTargetLeadMillis = const int.fromEnvironment(
      'KIWI_STREAM_TARGET_LEAD_MS',
      defaultValue: 400,
    ),
  }) async {
    if (!_isPrivateV4(address) ||
        port < 0 ||
        port > 65535 ||
        streamStartupBufferMillis < 0 ||
        streamStartupBufferMillis > 1000 ||
        streamTargetLeadMillis < 0 ||
        streamTargetLeadMillis > 1000 ||
        identity.revoked) {
      throw ArgumentError(
        'Invalid private address, identity, port, or stream buffer.',
      );
    }
    final server = await HttpServer.bindSecure(address, port, tls);
    server.idleTimeout = const Duration(seconds: 10);
    return PetWssHost._(
      server,
      identity,
      engine,
      onActivity,
      experimentalLeadWait,
      streamStartupBufferMillis,
      streamTargetLeadMillis,
    );
  }

  static bool _isPrivateV4(InternetAddress address) {
    if (address.type != InternetAddressType.IPv4) return false;
    final b = address.rawAddress;
    return b[0] == 127 ||
        b[0] == 10 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168);
  }

  Future<void> _reject(HttpRequest request, int status) async {
    request.response.statusCode = status;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    await request.response.close();
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (_closed ||
        request.method != 'GET' ||
        request.uri.path != '/v1/pet' ||
        request.uri.hasQuery ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      await _reject(request, HttpStatus.notFound);
      return;
    }
    final headers = request.headers[HttpHeaders.authorizationHeader];
    if (headers == null ||
        headers.length != 1 ||
        !identity._accepts(headers.single)) {
      await _reject(request, HttpStatus.unauthorized);
      return;
    }
    if (_claimed) {
      debugPrint('KIWI_PET: rejected 409 (claim held by stale session)');
      await _reject(request, HttpStatus.conflict);
      return;
    }
    _claimed = true;
    debugPrint('KIWI_PET: claim acquired');
    try {
      final socket = await WebSocketTransformer.upgrade(
        request,
        compression: CompressionOptions.compressionOff,
        maxPayloadLength: 4096,
      );
      if (_closed || identity.revoked) {
        await socket.close(WebSocketStatus.policyViolation);
        return;
      }
      _socket = socket;
      final session = PetWireSession(
        socket: socket,
        deviceId: identity.deviceId,
        engine: engine,
        isAuthorized: () => !_closed && !identity.revoked,
        validHello: _validHello,
        onPresence: (value) {
          // A previous session's snapshot is not evidence about this session.
          // The negotiated state_v1 peer will send a new requested snapshot.
          if (value) {
            _deviceState = 'unknown';
            _stateReceivedAt = null;
          }
          _present = value;
          onActivity?.call(value ? 'connected' : 'idle');
        },
        onDeviceState: (value) {
          _deviceState = value;
          _stateReceivedAt = DateTime.now().toUtc();
          onActivity?.call('state');
        },
        onActivity: onActivity,
        experimentalLeadWait: experimentalLeadWait,
        streamStartupBufferMillis: streamStartupBufferMillis,
        streamTargetLeadMillis: streamTargetLeadMillis,
      );
      _session = session;
      debugPrint('KIWI_PET: upgraded, starting session');
      session.start();
      await session.done;
      debugPrint('KIWI_PET: session finished');
    } on Object catch (error) {
      // Type only: never log audio, credentials, transcript or prompt content.
      debugPrint('KIWI_PET: session failed ${error.runtimeType}');
      try {
        await request.response.detachSocket(writeHeaders: false);
      } on Object {
        /* already detached */
      }
    } finally {
      _present = false;
      _socket = null;
      _session = null;
      _claimed = false;
      debugPrint('KIWI_PET: claim released');
    }
  }

  static bool _validHello(Map<String, dynamic> value) {
    const keys = {'type', 'fw_version', 'protocol_versions', 'caps'};
    if (value.length != keys.length ||
        !value.keys.toSet().containsAll(keys) ||
        value['type'] != 'pet.hello') {
      return false;
    }
    final fw = value['fw_version'],
        versions = value['protocol_versions'],
        caps = value['caps'];
    return fw is String &&
        RegExp(r'^[A-Za-z0-9_.+\-]{1,64}$').hasMatch(fw) &&
        versions is List &&
        versions.isNotEmpty &&
        versions.length <= 8 &&
        versions.every((v) => v is int && v >= 1 && v <= 255) &&
        versions.contains(2) &&
        versions.toSet().length == versions.length &&
        caps is List &&
        caps.length <= 16 &&
        caps.every(
          (c) => c is String && RegExp(r'^[a-z][a-z0-9_]{0,31}$').hasMatch(c),
        ) &&
        caps.toSet().length == caps.length;
  }

  Future<void> revoke() async {
    identity._revoked = true;
    final socket = _socket;
    if (socket != null) {
      try {
        await socket
            .close(WebSocketStatus.policyViolation)
            .timeout(const Duration(seconds: 2));
      } on Object {
        /* closed or stalled */
      }
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final socket = _socket;
    if (socket != null) {
      try {
        await socket
            .close(WebSocketStatus.goingAway)
            .timeout(const Duration(seconds: 2));
      } on Object {
        /* closed or stalled */
      }
    }
    await _server.close(force: true);
    await _requests.cancel();
  }
}

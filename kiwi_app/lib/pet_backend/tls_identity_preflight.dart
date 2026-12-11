import 'dart:async';
import 'dart:io';

/// Verifies the supplied phone TLS identity against the CA and hostname that
/// the pet is expected to use. This performs a genuine TLS handshake on
/// loopback without DNS or public network access and never sends credentials.
/// It does not provision the pet or prove its resolver/ESP TLS compatibility.
Future<void> verifyPhoneTlsIdentity({
  required SecurityContext serverContext,
  required String trustedCaPath,
  required String expectedHostname,
}) async {
  if (!_validHostname(expectedHostname) || trustedCaPath.isEmpty) {
    throw const FormatException(
      'A valid endpoint hostname and trust CA are required.',
    );
  }
  final SecurityContext trust;
  try {
    trust = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates(trustedCaPath);
  } on Object {
    throw const FormatException('Cannot load the configured test trust CA.');
  }
  SecureServerSocket? server;
  StreamSubscription<SecureSocket>? listener;
  Socket? raw;
  SecureSocket? verified;
  try {
    server = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      serverContext,
    );
    listener = server.listen(
      (connection) => connection.destroy(),
      onError: (Object _) {},
    );
    raw = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
      timeout: const Duration(seconds: 5),
    );
    // The preconnected loopback socket prevents DNS-based redirection, while
    // host remains the expected name for normal certificate verification.
    verified = await SecureSocket.secure(
      raw,
      host: expectedHostname,
      context: trust,
    ).timeout(const Duration(seconds: 5));
  } on Object {
    throw const FormatException(
      'TLS identity does not verify for the configured hostname and CA.',
    );
  } finally {
    verified?.destroy();
    raw?.destroy();
    await listener?.cancel();
    await server?.close();
  }
}

bool _validHostname(String value) {
  if (value.isEmpty || value.length > 253 || value != value.toLowerCase()) {
    return false;
  }
  final address = InternetAddress.tryParse(value);
  if (address != null) return address.type == InternetAddressType.IPv4;
  return value
      .split('.')
      .every(
        (label) =>
            label.length <= 63 &&
            RegExp(r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$').hasMatch(label),
      );
}

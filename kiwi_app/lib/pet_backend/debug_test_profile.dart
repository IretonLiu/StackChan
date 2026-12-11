import 'backend_service.dart';

/// Non-secret placeholders for the debug-only manual setup form.
/// Configure private endpoints, certificate paths and device credentials on
/// the phone; never embed working credentials in source or release builds.
const debugTestProfile = BackendSettings(
  listenAddress: '',
  serverHostname: '',
  trustedCaPath: '',
  port: 8443,
  certificatePath: '',
  privateKeyPath: '',
  petDeviceId: '',
  petToken: '',
  asrDirectory: '',
  vadModelPath: '',
  vadSha256: '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
  ttsDirectory: '',
  openRouterPreset: '',
);

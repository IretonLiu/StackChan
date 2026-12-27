import 'package:flutter/material.dart';

import 'main.dart' show muted;
import 'pet_backend/backend_service.dart';

/// A device report is a controller snapshot, not a physical pose or emotion.
/// Reports are sent on change, not periodically, so age alone cannot establish
/// that a connected device's state is stale. Always display its receipt time.
class PetStateView extends StatelessWidget {
  const PetStateView({super.key, required this.backend});
  final PhoneBackendStatus? backend;

  @override
  Widget build(BuildContext context) {
    final report = backend?.stateReceivedAt;
    final name = switch (backend?.deviceState) {
      'awake' => 'Awake',
      'sleeping' => 'Sleeping',
      'waking' => 'Waking',
      _ => 'Unknown',
    };
    final connected = backend?.petConnected == true;
    final String description;
    if (report == null) {
      description = connected
          ? 'Waiting for a state report from Kiwi.'
          : 'No state report available.';
    } else {
      final local = report.toLocal();
      String two(int value) => value.toString().padLeft(2, '0');
      final time =
          '${local.year}-${two(local.month)}-${two(local.day)} '
          '${two(local.hour)}:${two(local.minute)}';
      description = connected
          ? 'Last reported $time'
          : 'Last known report $time · Kiwi disconnected';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                '02  /  PET STATE',
                style: TextStyle(
                  color: muted,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: .5,
                ),
              ),
            ),
            Text(
              report == null ? 'Unknown' : name,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(description, style: const TextStyle(color: muted, fontSize: 12)),
      ],
    );
  }
}

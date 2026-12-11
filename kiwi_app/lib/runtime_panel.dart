// Superseded server-client experiment. Not mounted by the app.
import 'package:flutter/material.dart';

import 'kiwi_api.dart';

/// No credentials or transcripts are persisted or logged.
class ConnectionStateModel extends ChangeNotifier {
  KiwiApi? _api;
  List<PetRef> pets = [];
  PetRef? selected;
  RuntimeStatus? status;
  bool busy = false;
  String? error;
  int _generation = 0;
  bool _disposed = false;
  bool get signedIn => _api?.authenticated ?? false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> connect(String url, String username, String password) async {
    if (busy) return;
    final generation = ++_generation;
    busy = true;
    error = null;
    _notify();
    KiwiApi? candidate;
    try {
      candidate = KiwiApi(url);
      await candidate.login(username, password);
      final available = await candidate.pets();
      if (_disposed || generation != _generation) {
        candidate.close();
        return;
      }
      _api?.close();
      _api = candidate;
      candidate = null;
      pets = available;
      selected = available.length == 1 ? available.first : null;
      status = null;
      if (selected != null) status = await _api!.runtime(selected!);
      if (available.isEmpty) {
        error = 'No active pets are available for this account.';
      }
    } catch (exception) {
      candidate?.close();
      if (!_disposed && generation == _generation) {
        status = null;
        error = _errorMessage(exception);
      }
    } finally {
      if (!_disposed && generation == _generation) {
        busy = false;
        _notify();
      }
    }
  }

  Future<void> select(PetRef pet) async {
    if (busy || _api == null) return;
    selected = pet;
    await refresh();
  }

  Future<void> refresh() async {
    final api = _api, pet = selected;
    if (busy || api == null || pet == null) return;
    final generation = _generation;
    busy = true;
    error = null;
    status = null;
    _notify();
    try {
      final result = await api.runtime(pet);
      if (!_disposed && generation == _generation) status = result;
    } catch (exception) {
      if (!_disposed && generation == _generation) {
        error = _errorMessage(exception);
      }
    } finally {
      if (!_disposed && generation == _generation) {
        busy = false;
        _notify();
      }
    }
  }

  static String _errorMessage(Object exception) {
    if (exception is KiwiApiException) return exception.message;
    if (exception is FormatException) return exception.message;
    return 'Connection failed. Check the LAN address, trusted TLS certificate and server availability.';
  }

  void disconnect() {
    _generation++;
    _api?.close();
    _api = null;
    pets = [];
    selected = null;
    status = null;
    busy = false;
    error = null;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    disconnect();
    super.dispose();
  }
}

class RuntimePanel extends StatefulWidget {
  const RuntimePanel({super.key, required this.connection});
  final ConnectionStateModel connection;
  @override
  State<RuntimePanel> createState() => _RuntimePanelState();
}

class _RuntimePanelState extends State<RuntimePanel> {
  final url = TextEditingController(),
      username = TextEditingController(),
      password = TextEditingController();
  @override
  void dispose() {
    url.dispose();
    username.dispose();
    password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.connection,
    builder: (context, _) {
      final c = widget.connection;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'SERVER  /  PRIVATE LAN',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              letterSpacing: .6,
            ),
          ),
          const SizedBox(height: 12),
          if (!c.signedIn) ...[
            TextField(
              controller: url,
              keyboardType: TextInputType.url,
              autofillHints: null,
              decoration: const InputDecoration(
                labelText: 'Server HTTPS origin',
                hintText: 'https://server.example',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: username,
              autofillHints: null,
              decoration: const InputDecoration(
                labelText: 'Account username',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: password,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              autofillHints: null,
              decoration: const InputDecoration(
                labelText: 'Account password',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            FilledButton(
              onPressed: c.busy
                  ? null
                  : () async {
                      final enteredPassword = password.text;
                      password.clear();
                      await c.connect(url.text, username.text, enteredPassword);
                    },
              child: Text(c.busy ? 'CONNECTING…' : 'CONNECT SERVER'),
            ),
            const Text(
              'HTTPS with a trusted certificate is required. The session stays in memory only.',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ] else ...[
            Text('SIGNED IN  /  ${c.pets.length} ACTIVE PET(S) AT LAST CHECK'),
            const Text(
              'Clearing the local session does not revoke it on the server.',
              style: TextStyle(fontSize: 12, color: Colors.grey),
            ),
            if (c.pets.length > 1)
              DropdownButton<PetRef>(
                value: c.selected,
                hint: const Text('Select a pet'),
                isExpanded: true,
                items: c.pets
                    .map(
                      (pet) => DropdownMenuItem(
                        value: pet,
                        child: Text('${pet.household} / ${pet.device}'),
                      ),
                    )
                    .toList(),
                onChanged: c.busy
                    ? null
                    : (pet) {
                        if (pet != null) c.select(pet);
                      },
              ),
            if (c.selected != null) Text('PET  /  ${c.selected!.device}'),
            const SizedBox(height: 12),
            if (c.status case final status?) ...[
              _row(
                'PET AT LAST CHECK',
                status.connected ? 'Connected' : 'Offline',
              ),
              _row(
                'LAST DEVICE STATE',
                status.receivedAt == null
                    ? 'Unknown'
                    : '${status.state} (last report)',
              ),
              _row(
                'ASR',
                '${status.asrProvider} / ${status.asrModel ?? 'model not reported'}',
              ),
              _row(
                'TTS',
                status.ttsEnabled
                    ? '${status.ttsProvider} / ${status.ttsVoice ?? 'voice not reported'}'
                    : 'Disabled',
              ),
              _row(
                'LLM',
                '${status.llmProvider} / ${status.llmModel ?? 'model not reported'}',
              ),
              const Text(
                'Configured providers are not health checks. An OpenRouter preset may select a different underlying model.',
                style: TextStyle(color: Colors.grey, fontSize: 12),
              ),
              const SizedBox(height: 8),
              const Text(
                'Request timing, conversation history, chat and model changes are not available yet.',
                style: TextStyle(color: Colors.grey, fontSize: 12),
              ),
            ],
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: c.busy || c.selected == null ? null : c.refresh,
                    child: const Text('REFRESH'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    onPressed: c.busy ? null : c.disconnect,
                    child: const Text('CLEAR LOCAL SESSION'),
                  ),
                ),
              ],
            ),
          ],
          if (c.busy) const LinearProgressIndicator(),
          if (c.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(
                c.error!,
                style: const TextStyle(color: Colors.orangeAccent),
              ),
            ),
        ],
      );
    },
  );

  Widget _row(String label, String value) => Padding(
    padding: const EdgeInsets.only(bottom: 9),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 128,
          child: Text(
            label,
            style: const TextStyle(fontSize: 10, color: Colors.grey),
          ),
        ),
        Expanded(child: Text(value, style: const TextStyle(fontSize: 13))),
      ],
    ),
  );
}

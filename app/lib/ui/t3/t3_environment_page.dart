import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:t3_client/t3_client.dart';

import '../../l10n/t3_text.dart';
import '../../state/t3_hosts_state.dart';
import '../shell/page_frame.dart';
import 't3_connect_page.dart';

class T3EnvironmentPage extends ConsumerStatefulWidget {
  const T3EnvironmentPage({super.key});

  @override
  ConsumerState<T3EnvironmentPage> createState() => _T3EnvironmentPageState();
}

class _T3EnvironmentPageState extends ConsumerState<T3EnvironmentPage> {
  final _name = TextEditingController();
  final _address = TextEditingController();
  final _credential = TextEditingController();
  bool _allowHttp = false;
  bool _working = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    _credential.dispose();
    super.dispose();
  }

  Future<void> _pair() async {
    final text = T3Text(context);
    final uri = Uri.tryParse(_address.text.trim());
    if (_name.text.trim().isEmpty || uri == null || !uri.hasAuthority ||
        !const ['https', 'http'].contains(uri.scheme) || uri.userInfo.isNotEmpty ||
        uri.hasQuery || uri.hasFragment || _credential.text.trim().isEmpty) {
      setState(() => _error = text.invalid);
      return;
    }
    setState(() { _working = true; _error = null; });
    try {
      await ref.read(t3HostsProvider.notifier).pair(name: _name.text.trim(), baseUri: uri,
        credential: _credential.text.trim(), allowHttp: _allowHttp);
      _credential.clear();
      if (mounted) Navigator.of(context).pop();
    } catch (error) {
      if (mounted) setState(() => _error = '${text.failure} · ${error is T3Exception ? error.code : 't3-pairing-failed'}');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = T3Text(context);
    return AppPage.list(title: text.add, children: [
      Padding(padding: const EdgeInsets.symmetric(horizontal: 24), child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(text.cloudUnsupported),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _working ? null : () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const T3ConnectPage(fromEnvironmentPage: true))),
             icon: const Icon(Icons.cloud), label: Text(text.connectCloud)),
          const SizedBox(height: 20),
          TextField(controller: _name, enabled: !_working, decoration: InputDecoration(labelText: text.title)),
          const SizedBox(height: 12),
          TextField(controller: _address, enabled: !_working, autocorrect: false, keyboardType: TextInputType.url,
            decoration: InputDecoration(labelText: text.address, hintText: 'https://t3.example.com')),
          const SizedBox(height: 12),
          TextField(controller: _credential, enabled: !_working, obscureText: true, autocorrect: false,
            enableSuggestions: false, decoration: InputDecoration(labelText: text.credential)),
          const SizedBox(height: 12),
          Text(text.pairingHelp),
          const SizedBox(height: 12),
          SwitchListTile.adaptive(contentPadding: EdgeInsets.zero, title: Text(text.allowHttp),
            subtitle: Text(text.httpWarning), value: _allowHttp,
            onChanged: _working ? null : (value) => setState(() => _allowHttp = value)),
          if (_error != null) Padding(padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
          const SizedBox(height: 16),
          FilledButton(onPressed: _working ? null : _pair,
            child: _working ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) : Text(text.connect)),
        ],
      )),
    ]);
  }
}

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'nis_client.dart';

class NisSignIn extends StatefulWidget {
  const NisSignIn({super.key, required this.signIn, required this.onSuccess});

  final Future<void> Function(String username, String password) signIn;
  final VoidCallback onSuccess;

  @override
  State<NisSignIn> createState() => _NisSignInState();
}

class _NisSignInState extends State<NisSignIn> {
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.unlocked_this_device,
    ),
  );
  static const _credentialsKey = 'nistest.login.credentials';

  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  bool _loading = true;
  bool _remember = false;
  bool _storageAvailable = true;
  String? _error;

  bool get _working => _loading || _busy;

  @override
  void initState() {
    super.initState();
    _restoreCredentials();
  }

  Future<void> _restoreCredentials() async {
    try {
      final saved = await _storage.read(key: _credentialsKey);
      if (!mounted || saved == null) return;
      if (jsonDecode(saved) case {
        'username': final String username,
        'password': final String password,
      } when username.isNotEmpty && password.isNotEmpty) {
        _username.text = username;
        _password.text = password;
        _remember = true;
      }
    } on FormatException {
      // The form stays empty if the saved record cannot be decoded.
    } on PlatformException {
      _storageAvailable = false;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _changeRemember(bool? checked) async {
    if (checked == null || _working) return;
    if (checked) {
      setState(() => _remember = true);
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await _storage.delete(key: _credentialsKey);
      if (mounted) setState(() => _remember = false);
    } on PlatformException {
      if (mounted) {
        setState(
          () => _error = 'Сақталған кіру деректерін өшіру мүмкін болмады.',
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _submit() async {
    if (_working) return;
    final username = _username.text.trim();
    final password = _password.text;
    if (username.isEmpty || password.isEmpty) {
      setState(() => _error = 'Логин мен құпиясөзді енгізіңіз.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.signIn(username, password);
      if (!mounted) return;
      if (_remember) {
        try {
          await _storage.write(
            key: _credentialsKey,
            value: jsonEncode({'username': username, 'password': password}),
          );
        } on PlatformException {
          if (mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
              const SnackBar(
                content: Text(
                  'Кіру деректерін осы құрылғыда сақтау мүмкін болмады.',
                ),
              ),
            );
          }
        }
      }
      if (!mounted) return;
      _password.clear();
      widget.onSuccess();
    } on NisError catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text(NisClient.host, textAlign: TextAlign.center),
      const SizedBox(height: 16),
      TextField(
        controller: _username,
        enabled: !_working,
        autocorrect: false,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(labelText: 'Логин'),
      ),
      TextField(
        controller: _password,
        enabled: !_working,
        autocorrect: false,
        obscureText: true,
        enableSuggestions: false,
        onSubmitted: (_) => _submit(),
        decoration: const InputDecoration(labelText: 'Құпиясөз'),
      ),
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: const Text('Есте сақтау'),
        subtitle: _storageAvailable
            ? null
            : const Text('Қорғалған қойма қолжетімсіз.'),
        value: _remember,
        onChanged: _working || !_storageAvailable ? null : _changeRemember,
      ),
      if (_error case final error?)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      const SizedBox(height: 12),
      FilledButton(
        onPressed: _working ? null : _submit,
        child: Text(_busy ? 'Кіріп жатыр…' : 'Кіру'),
      ),
    ],
  );
}

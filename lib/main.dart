import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'nis_client.dart';
import 'nis_scanner.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const BilimOmr());
}

class BilimOmr extends StatelessWidget {
  const BilimOmr({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'BilimOMR Mobile',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: const Color(0xff087c71)),
    home: const _Home(),
  );
}

class _Home extends StatefulWidget {
  const _Home();

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  final _client = NisClient();
  bool _signedIn = false;

  Future<bool> _authenticate() async =>
      await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('Жүйеге қайта кіру'),
          content: SingleChildScrollView(
            child: _SignIn(
              client: _client,
              onSuccess: () => Navigator.pop(context, true),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Болдырмау'),
            ),
          ],
        ),
      ) ??
      false;

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_signedIn) {
      return NisScanner(client: _client, authenticate: _authenticate);
    }
    return Scaffold(
      appBar: AppBar(title: const Text('BilimOMR Mobile')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: _SignIn(
                client: _client,
                onSuccess: () => setState(() => _signedIn = true),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SignIn extends StatefulWidget {
  const _SignIn({required this.client, required this.onSuccess});

  final NisClient client;
  final VoidCallback onSuccess;

  @override
  State<_SignIn> createState() => _SignInState();
}

class _SignInState extends State<_SignIn> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  Future<void> _submit() async {
    if (_busy) return;
    if (_username.text.trim().isEmpty || _password.text.isEmpty) {
      setState(() => _error = 'Логин мен құпиясөзді енгізіңіз.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.client.signIn(_username.text.trim(), _password.text);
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
        enabled: !_busy,
        autocorrect: false,
        textInputAction: TextInputAction.next,
        decoration: const InputDecoration(labelText: 'Логин'),
      ),
      TextField(
        controller: _password,
        enabled: !_busy,
        autocorrect: false,
        obscureText: true,
        enableSuggestions: false,
        onSubmitted: (_) => _submit(),
        decoration: const InputDecoration(labelText: 'Құпиясөз'),
      ),
      if (_error case final error?)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(
            error,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ),
      const SizedBox(height: 20),
      FilledButton(
        onPressed: _busy ? null : _submit,
        child: Text(_busy ? 'Кіріп жатыр…' : 'Кіру'),
      ),
    ],
  );
}

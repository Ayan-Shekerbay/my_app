import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'nis_client.dart';
import 'nis_scanner.dart';
import 'nis_sign_in.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  runApp(const BilimOmr());
}

class BilimOmr extends StatelessWidget {
  const BilimOmr({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'NISTest',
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
            child: NisSignIn(
              signIn: _client.signIn,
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
      appBar: AppBar(title: const Text('NISTest')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: NisSignIn(
                signIn: _client.signIn,
                onSuccess: () => setState(() => _signedIn = true),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

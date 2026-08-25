import 'package:flick_code_push/flick_code_push.dart';
import 'package:flutter/material.dart';

void main() {
  runApp(const CounterApp());

  // Tells the updater this patch is healthy, once a frame has actually
  // rendered. Without this call, every patch is rolled back after two launches.
  FlickCodePush.confirmAfterFirstFrame();
}

class CounterApp extends StatelessWidget {
  const CounterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Flick counter demo',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      home: const CounterPage(),
    );
  }
}

class CounterPage extends StatefulWidget {
  const CounterPage({super.key});

  @override
  State<CounterPage> createState() => _CounterPageState();
}

class _CounterPageState extends State<CounterPage> {
  int _counter = 0;
  int _patchNumber = 0;
  String _status = '';
  bool _checking = false;

  // Change this string, ship a patch, and watch it change without a reinstall.
  static const String _greeting = 'You have pushed the button this many times:';

  @override
  void initState() {
    super.initState();
    FlickCodePush.currentPatchNumber.then((n) {
      if (mounted) setState(() => _patchNumber = n);
    });
  }

  Future<void> _checkForUpdate() async {
    setState(() {
      _checking = true;
      _status = 'Checking...';
    });
    final result = await FlickCodePush.checkForUpdate();
    if (!mounted) return;
    setState(() {
      _checking = false;
      _status = switch (result.status) {
        FlickUpdateStatus.installed =>
          'Patch ${result.patchNumber} staged. Fully close and reopen the app.',
        FlickUpdateStatus.upToDate => 'No new patch.',
        FlickUpdateStatus.failed => 'Failed: ${result.reason}',
        FlickUpdateStatus.disabled => 'Code push is not active in this build.',
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        backgroundColor: theme.colorScheme.inversePrimary,
        title: const Text('Flick counter demo'),
      ),
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(_greeting),
            Text('$_counter', style: theme.textTheme.headlineMedium),
            const SizedBox(height: 32),
            Chip(
              label: Text(
                _patchNumber == 0 ? 'Store build (unpatched)' : 'Patch $_patchNumber',
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.tonal(
              onPressed: _checking ? null : _checkForUpdate,
              child: const Text('Check for update'),
            ),
            if (_status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
                child: Text(_status, textAlign: TextAlign.center),
              ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () => setState(() => _counter++),
        child: const Icon(Icons.add),
      ),
    );
  }
}

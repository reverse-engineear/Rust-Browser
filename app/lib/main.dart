import 'package:flutter/material.dart';

import 'ui/home_page.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  String? initialUrl;
  for (final arg in args) {
    final value = arg.startsWith('--url=') ? arg.substring(6) : arg;
    if (value.isNotEmpty && !value.startsWith('-')) {
      initialUrl = value;
      break;
    }
  }
  runApp(RustBrowserApp(initialUrl: initialUrl));
}

class RustBrowserApp extends StatelessWidget {
  final String? initialUrl;

  const RustBrowserApp({super.key, this.initialUrl});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Rust Browser',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF07090C),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF8A00),
          secondary: Color(0xFF58C4FF),
          surface: Color(0xFF11161D),
        ),
      ),
      home: BrowserHome(initialUrl: initialUrl),
    );
  }
}

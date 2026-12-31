import 'package:flutter/material.dart';
import 'screens/home_screen.dart';
import 'theme/cartoon_theme.dart';

void main() => runApp(const ImposterApp());

class ImposterApp extends StatelessWidget {
  const ImposterApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Imposter Party',
      theme: CartoonTheme.build(),
      home: const HomeScreen(),
    );
  }
}

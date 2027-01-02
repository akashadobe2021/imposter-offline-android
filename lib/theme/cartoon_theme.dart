import 'package:flutter/material.dart';

class CartoonTheme {
  static const Color cream = Color(0xFFFFF8E9);
  static const Color surface = Color(0xFFFFFFFF);
  static const Color ink = Color(0xFF24213B);
  static const Color mutedInk = Color(0xFF58516E);
  static const Color purple = Color(0xFF7657E8);
  static const Color purpleInk = Color(0xFF4F34BA);
  static const Color purpleSoft = Color(0xFFEBE5FF);
  static const Color orange = Color(0xFFFF8A45);
  static const Color orangeInk = Color(0xFFA84208);
  static const Color orangeSoft = Color(0xFFFFE7D9);
  static const Color coral = Color(0xFFFF5A5F);
  static const Color coralButton = Color(0xFFD1343B);
  static const Color coralInk = Color(0xFFB52128);
  static const Color coralSoft = Color(0xFFFFE0E1);
  static const Color mint = Color(0xFF2EC4B6);
  static const Color mintInk = Color(0xFF0E6B62);
  static const Color mintSoft = Color(0xFFD9F7F4);
  static const Color yellow = Color(0xFFFFC947);
  static const Color yellowSoft = Color(0xFFFFF2CC);
  static const Color sky = Color(0xFF4EA8DE);
  static const Color skySoft = Color(0xFFDEF0FC);
  static const Color disabledBg = Color(0xFFE0DCE8);
  static const Color disabledFg = Color(0xFF524D63);

  static ThemeData build() => ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: cream,
        colorScheme: ColorScheme.fromSeed(
          seedColor: purple,
          surface: cream,
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: cream,
          foregroundColor: ink,
          elevation: 0,
          scrolledUnderElevation: 0,
          centerTitle: true,
          titleTextStyle: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w900,
            color: ink,
            letterSpacing: 0.4,
          ),
        ),
        textTheme: const TextTheme(
          headlineLarge: TextStyle(fontWeight: FontWeight.w900, color: ink),
          headlineMedium: TextStyle(fontWeight: FontWeight.w900, color: ink),
          titleLarge: TextStyle(fontWeight: FontWeight.w900, color: ink),
          titleMedium: TextStyle(fontWeight: FontWeight.w800, color: ink),
          bodyLarge: TextStyle(color: ink, fontWeight: FontWeight.w600),
          bodyMedium: TextStyle(color: ink, fontWeight: FontWeight.w500),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: surface,
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(18),
            borderSide: const BorderSide(color: ink, width: 2.5),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(18),
            borderSide: const BorderSide(color: ink, width: 2.5),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(18),
            borderSide: const BorderSide(color: purple, width: 3),
          ),
        ),
        sliderTheme: const SliderThemeData(
          activeTrackColor: purple,
          inactiveTrackColor: purpleSoft,
          thumbColor: yellow,
          overlayColor: Color(0x337657E8),
          trackHeight: 8,
        ),
      );
}

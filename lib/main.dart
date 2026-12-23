import 'package:flutter/material.dart';

import 'ads.dart';
import 'analytics.dart';
import 'home_screen.dart';
import 'notice.dart';
import 'premium.dart';
import 'purchases.dart';
import 'reminder.dart';
import 'ui_colors.dart';
import 'ui_kit.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Analytics.init();
  await Ads.loadEntitlement();
  await Premium.load();
  Purchases.init();
  await Reminder.init();
  runApp(const EchomicApp());
}

class EchomicApp extends StatelessWidget {
  const EchomicApp({super.key});

  static ThemeData _theme() {
    final cs = ColorScheme.fromSeed(
      seedColor: kNeonA,
      brightness: Brightness.dark,
    ).copyWith(
      surface: kStageBg,
      surfaceContainer: const Color(0xFF17121F),
      surfaceContainerHigh: const Color(0xFF1F1829),
      surfaceContainerHighest: const Color(0xFF2A2236),
    );
    return ThemeData(
      colorScheme: cs,
      useMaterial3: true,
      scaffoldBackgroundColor: cs.surface,
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        foregroundColor: cs.onSurface,
        titleTextStyle: TextStyle(
            fontSize: 18, fontWeight: FontWeight.w600, color: cs.onSurface),
      ),
      cardTheme: CardThemeData(
        color: kPanel,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(kRadiusPanel),
          side: const BorderSide(color: kPanelBorder),
        ),
      ),
      // Menus lift off the page: a lighter surface, a hairline and a shadow.
      popupMenuTheme: PopupMenuThemeData(
        color: cs.surfaceContainerHighest,
        elevation: 8,
        shadowColor: Colors.black,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: Color(0x1FFFFFFF)),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: cs.surfaceContainerHighest,
        actionTextColor: const Color(0xFFCDB4FF),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Color(0xFF1B1824),
        showDragHandle: true,
        shape: RoundedRectangleBorder(
          borderRadius:
              BorderRadius.vertical(top: Radius.circular(kRadiusSheet)),
        ),
      ),
      // Width stays free: Size.fromHeight would make every button in a Row
      // demand infinite width.
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(64, 52),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(kRadiusButton)),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(64, 52),
          shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(kRadiusButton)),
        ),
      ),
      sliderTheme: const SliderThemeData(
        trackHeight: 4,
        thumbShape: RoundSliderThumbShape(enabledThumbRadius: 9),
        overlayShape: RoundSliderOverlayShape(overlayRadius: 24),
        activeTrackColor: kNeonA,
        inactiveTrackColor: kTrackOff,
        trackShape: OutlinedSliderTrackShape(),
        thumbColor: Color(0xFFE6D6FF),
      ),
      chipTheme: ChipThemeData(
        shape: const StadiumBorder(),
        backgroundColor: kChipFill,
        selectedColor: kChipSelected,
        side: WidgetStateBorderSide.resolveWith((states) =>
            states.contains(WidgetState.selected)
                ? const BorderSide(color: kNeonA)
                : BorderSide.none),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '에코마이크',
      debugShowCheckedModeBanner: false,
      theme: _theme(),
      navigatorObservers: [noticeRoutes],
      home: const HomeScreen(),
    );
  }
}

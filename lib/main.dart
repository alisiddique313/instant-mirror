import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'features/home/home_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    const options = WindowOptions(
      size: Size(1180, 780),
      minimumSize: Size(760, 540),
      center: true,
      backgroundColor: Color(0xFF050505),
      title: 'Instant Mirror',
      titleBarStyle: TitleBarStyle.hidden,
    );
    await windowManager.waitUntilReadyToShow(options, () async {
      await windowManager.show();
      await windowManager.focus();
    });
  }
  runApp(const InstantMirrorApp());
}

class InstantMirrorApp extends StatelessWidget {
  const InstantMirrorApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Instant Mirror',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: Brightness.dark,
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF7C6CFF),
            brightness: Brightness.dark,
          ),
          scaffoldBackgroundColor: const Color(0xFF0B0D14),
          useMaterial3: true,
        ),
        home: const HomePage(),
      );
}

import 'package:material_ui/material_ui.dart';
import 'features/home/home_page.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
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

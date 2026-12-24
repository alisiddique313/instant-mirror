/// Visible build label.
///
/// Staging builds show `staging`.
/// Release builds show the GitHub release tag, for example `v1.0.30`.
class AppVersionLabel {
  static const channel = String.fromEnvironment(
    'APP_CHANNEL',
    defaultValue: 'staging',
  );
  static const version = String.fromEnvironment('APP_VERSION');

  static String get text {
    if (channel == 'release' && version.isNotEmpty) {
      return version.startsWith('v') ? version : 'v$version';
    }
    return 'staging';
  }
}

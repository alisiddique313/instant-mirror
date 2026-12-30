/// Visible build label.
///
/// Staging builds show `staging-1.2.5`.
/// Release builds show the GitHub release tag, for example `v1.0.30`.
class AppVersionLabel {
  static const channel = String.fromEnvironment(
    'APP_CHANNEL',
    defaultValue: 'staging',
  );
  static const version = String.fromEnvironment(
    'APP_VERSION',
    defaultValue: 'staging-1.2.5',
  );

  static String get text {
    if (channel == 'release' && version.isNotEmpty) {
      return version.startsWith('v') ? version : 'v$version';
    }
    if (version.isEmpty) {
      return 'staging-1.2.5';
    }
    return version.startsWith('staging') ? version : 'staging-$version';
  }
}

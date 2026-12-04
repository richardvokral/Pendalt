/// Which build is running, for logs and bug reports. CI passes the commit:
/// `--dart-define=PENDALT_BUILD=<sha>` (see .github/workflows/android.yml).
const String pendaltBuild = String.fromEnvironment('PENDALT_BUILD', defaultValue: 'local');

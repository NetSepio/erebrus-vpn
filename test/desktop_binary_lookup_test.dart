import 'package:erebrus_vpn/vpn/singbox_desktop_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// VPN-09: the tunnel runs whatever binary this finds, so release builds look
/// only next to the app.
void main() {
  final exe = p.join(p.separator, 'opt', 'erebrus', 'erebrus_vpn');
  final cwd = p.join(p.separator, 'home', 'someone', 'Downloads');
  final environment = {'EREBRUS_SINGBOX': p.join(cwd, 'sing-box')};

  List<String> candidates({required bool development}) =>
      SingboxDesktopRunner.binaryCandidates(
        executable: exe,
        workingDirectory: cwd,
        environment: environment,
        development: development,
        windows: false,
        macOS: false,
      );

  test('release builds ignore the working directory and EREBRUS_SINGBOX', () {
    final found = candidates(development: false);
    expect(found, [
      p.join(p.dirname(exe), 'sing-box'),
      p.join(p.dirname(exe), 'data', 'sing-box'),
    ]);
    expect(found.where((c) => c.startsWith(cwd)), isEmpty);
  });

  test(
    'development builds also look in the checkout and honour the env var',
    () {
      final found = candidates(development: true);
      expect(found.first, environment['EREBRUS_SINGBOX']);
      expect(found, contains(p.join(cwd, 'bin', 'sing-box')));
      expect(found, contains(p.join(p.dirname(exe), 'sing-box')));
    },
  );

  test('macOS release builds look in the app bundle resources first', () {
    final found = SingboxDesktopRunner.binaryCandidates(
      executable: exe,
      workingDirectory: cwd,
      environment: environment,
      development: false,
      windows: false,
      macOS: true,
    );
    expect(found.first, p.join(p.dirname(exe), '..', 'Resources', 'sing-box'));
    expect(found.where((c) => c.startsWith(cwd)), isEmpty);
  });
}

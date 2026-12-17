import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Port and credentials of the loopback mixed inbound on Android, iOS and
/// macOS, where the system tunnel carries traffic and the inbound only serves
/// the app's own egress probe.
///
/// Every app on the device can reach 127.0.0.1. A fixed, open port let any of
/// them send traffic through the tunnel past split-tunnel exclusion, and
/// recognise the app by its ports. The port is random per install and the
/// inbound requires these credentials.
///
/// Windows and Linux keep the fixed, open port: the system proxy points
/// there, and system proxy settings carry no credentials.
@immutable
class LocalProxyAccess {
  const LocalProxyAccess({
    required this.port,
    required this.username,
    required this.password,
  });

  final int port;
  final String username;
  final String password;

  /// Ports are drawn from here: below the ephemeral ranges Android (32768+)
  /// and Apple (49152+) use for outgoing connections, and away from the
  /// well-known proxy ports (1080, 7890, 8080, 9090, 10808).
  static const int minPort = 20000;
  static const int portSpan = 10000;

  static const _prefsKey = 'vpn.local_proxy_access.v1';

  static LocalProxyAccess _current = generate();

  /// The values in force. Until [load] runs this is a fresh random set, so a
  /// config is never built with a fixed port or without credentials.
  static LocalProxyAccess get current => _current;

  @visibleForTesting
  static set current(LocalProxyAccess value) => _current = value;

  /// `username:password@127.0.0.1:port`, for an HTTP client's proxy setting.
  String proxyAuthority(String host) => '$username:$password@$host:$port';

  /// The sing-box `users` entry for the mixed inbound.
  Map<String, String> get user => {'username': username, 'password': password};

  /// Reads the values this install uses, creating and saving them the first
  /// time. They must survive a restart: on iOS and macOS the extension keeps
  /// running the config it was given while the app is relaunched, and the
  /// app's probe has to reach that inbound.
  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = _parse(prefs.getString(_prefsKey));
      if (stored != null) {
        _current = stored;
        return;
      }
      final fresh = generate();
      _current = fresh;
      await prefs.setString(_prefsKey, jsonEncode(fresh._toJson()));
    } catch (e) {
      debugPrint('[VPN] local proxy settings unavailable (${e.runtimeType})');
    }
  }

  static LocalProxyAccess generate([Random? random]) {
    final rng = random ?? Random.secure();
    String hex(int bytes) => [
      for (var i = 0; i < bytes; i++) rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    return LocalProxyAccess(
      port: minPort + rng.nextInt(portSpan),
      username: hex(8),
      password: hex(16),
    );
  }

  static LocalProxyAccess? _parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      final port = json['port'];
      final username = json['username'];
      final password = json['password'];
      if (port is! int ||
          port < minPort ||
          port >= minPort + portSpan ||
          username is! String ||
          password is! String ||
          !_isHex(username) ||
          !_isHex(password)) {
        return null;
      }
      return LocalProxyAccess(port: port, username: username, password: password);
    } catch (_) {
      return null;
    }
  }

  /// Hex only, so the values can sit in a proxy URL's user info as they are.
  static bool _isHex(String value) =>
      value.length >= 8 && RegExp(r'^[0-9a-f]+$').hasMatch(value);

  Map<String, Object> _toJson() => {
    'port': port,
    'username': username,
    'password': password,
  };
}

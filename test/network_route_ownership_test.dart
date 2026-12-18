import 'package:erebrus_vpn/vpn/network_route_ownership.dart';
import 'package:erebrus_vpn/vpn/private_network_flag.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('overlapping private CIDRs are rejected', () {
    final routes = _enabledRoutes();
    routes.attachPrivateNetwork(networkId: 'lab', prefixes: ['10.0.0.0/16']);
    routes.setInternetExit('exit-a');

    expect(
      () => routes.attachPrivateNetwork(
        networkId: 'office',
        prefixes: ['10.0.1.5/24'],
      ),
      throwsA(
        isA<RouteOwnershipException>().having(
          (error) => error.message,
          'message',
          contains('Overlapping CIDRs are rejected'),
        ),
      ),
    );
    expect(
      () => routes.attachPrivateNetwork(
        networkId: 'office',
        prefixes: ['10.0.0.9/16'],
      ),
      throwsA(isA<RouteOwnershipException>()),
    );
    expect(
      () => routes.attachPrivateNetwork(
        networkId: 'lab',
        prefixes: ['10.0.5.1/32'],
      ),
      throwsA(isA<RouteOwnershipException>()),
    );
    expect(
      () => routes.attachPrivateNetwork(
        networkId: 'office',
        prefixes: ['10.1.0.0/24', '10.1.0.9/16'],
      ),
      throwsA(isA<RouteOwnershipException>()),
    );

    final identical = _enabledRoutes();
    identical.attachPrivateNetwork(
      networkId: 'lab',
      prefixes: ['192.168.10.4/32'],
    );
    expect(
      () => identical.attachPrivateNetwork(
        networkId: 'office',
        prefixes: ['192.168.10.4/32'],
      ),
      throwsA(isA<RouteOwnershipException>()),
    );

    expect(routes.networkIds, ['lab']);
    expect(routes.prefixesOf('lab'), ['10.0.0.0/16']);
    expect(routes.prefixesOf('office'), isEmpty);
    expect(routes.internetExitId, 'exit-a');
    expect(identical.networkIds, ['lab']);
    expect(identical.prefixesOf('office'), isEmpty);
  });

  test('two private networks and one Internet exit can coexist', () {
    final routes = _enabledRoutes();
    routes.attachPrivateNetwork(
      networkId: 'lab',
      prefixes: ['100.64.1.9/24', '100.64.2.5/32'],
    );
    routes.attachPrivateNetwork(networkId: 'office', prefixes: ['10.8.0.0/16']);
    routes.setInternetExit('exit-a');
    routes.setInternetExit('exit-a');

    expect(routes.networkIds, ['lab', 'office']);
    expect(routes.prefixesOf('lab'), ['100.64.1.0/24', '100.64.2.5/32']);
    expect(routes.prefixesOf('office'), ['10.8.0.0/16']);
    expect(routes.prefixesOf('lab'), isNot(contains('10.8.0.0/16')));
    expect(routes.internetExitId, 'exit-a');
    expect(
      () => routes.setInternetExit('exit-b'),
      throwsA(
        isA<RouteOwnershipException>().having(
          (error) => error.message,
          'message',
          contains('at most one Internet default exit'),
        ),
      ),
    );
    expect(routes.internetExitId, 'exit-a');
    expect(routes.prefixesOf('lab'), ['100.64.1.0/24', '100.64.2.5/32']);
    expect(routes.prefixesOf('office'), ['10.8.0.0/16']);
  });

  test(
    'disconnecting one network keeps the other prefixes and the Internet exit',
    () {
      final routes = _enabledRoutes();
      routes.attachPrivateNetwork(
        networkId: 'lab',
        prefixes: ['100.64.0.0/24'],
      );
      routes.attachPrivateNetwork(
        networkId: 'office',
        prefixes: ['10.8.0.0/16', '10.9.0.0/16'],
      );
      routes.setInternetExit('exit-a');

      routes.disconnectNetwork('lab');

      expect(routes.networkIds, ['office']);
      expect(routes.prefixesOf('lab'), isEmpty);
      expect(routes.prefixesOf('office'), ['10.8.0.0/16', '10.9.0.0/16']);
      expect(routes.internetExitId, 'exit-a');

      routes.attachPrivateNetwork(
        networkId: 'guest',
        prefixes: ['100.64.0.0/24'],
      );
      expect(routes.networkIds, ['guest', 'office']);
      expect(routes.prefixesOf('guest'), ['100.64.0.0/24']);
      expect(routes.prefixesOf('office'), ['10.8.0.0/16', '10.9.0.0/16']);
      expect(routes.internetExitId, 'exit-a');

      routes.disconnectInternetExit();
      expect(routes.internetExitId, isNull);
      expect(routes.prefixesOf('guest'), ['100.64.0.0/24']);
      expect(routes.prefixesOf('office'), ['10.8.0.0/16', '10.9.0.0/16']);
    },
  );

  test('route ownership stays off with the private-network flag', () {
    expect(kPrivateNetworksCompileFlag, isFalse);
    expect(privateNetworksEnabled(), isFalse);
    final routes = NetworkRouteOwnership();
    expect(
      () => routes.attachPrivateNetwork(
        networkId: 'lab',
        prefixes: ['10.0.0.0/24'],
      ),
      throwsA(isA<RouteOwnershipException>()),
    );
    expect(
      () => routes.setInternetExit('exit-a'),
      throwsA(isA<RouteOwnershipException>()),
    );
    expect(routes.networkIds, isEmpty);
    expect(routes.internetExitId, isNull);

    var enabled = true;
    final gated = NetworkRouteOwnership(enabled: () => enabled);
    gated.attachPrivateNetwork(networkId: 'lab', prefixes: ['10.0.0.0/24']);
    gated.setInternetExit('exit-a');
    enabled = false;
    expect(
      () => gated.disconnectNetwork('lab'),
      throwsA(isA<RouteOwnershipException>()),
    );
    expect(
      () => gated.disconnectInternetExit(),
      throwsA(isA<RouteOwnershipException>()),
    );
    expect(gated.prefixesOf('lab'), ['10.0.0.0/24']);
    expect(gated.internetExitId, 'exit-a');
  });
}

NetworkRouteOwnership _enabledRoutes() =>
    NetworkRouteOwnership(enabled: () => true);

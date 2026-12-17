import 'dart:convert';
import 'dart:io';

import 'package:erebrus_vpn/vpn/pq/desktop_psk_sealer.dart';
import 'package:erebrus_vpn/vpn/pq/pq_models.dart';
import 'package:erebrus_vpn/vpn/pq/psk_sealer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

// The node-made vector shared with native/erebruspq's
// TestSharedSignatureVector: its signature verifies, so sealing succeeds.
const _nodeId = '12D3KooWJ1TsijH7H5F74hfAD5XishQz3sxrmAtVY37GtNd9CqYf';
const _nodeWg = 'wOLuwnTGzkkCC1WiV2t5HpJ56FftZyXTK0WnWxSDFkI=';
const _recipient =
    'age1pq13ya5dqjj0zm4e34lxjdj9gvxv95uwgw598yd0yy23z6jfuyft6r36a0v267ukrgawvy89qmecj53cat4fj7z38r7jp4mh9flyt384z8xwlu65jkd5zhy9wyj4a95x4x88q4ahqq4v0phdj6xf26zld5zhs6f2frh9d9hwe276h7fu8k5psa8p0795s5lf6t279tn8y4sw05rxj23v88xp92dgaa45jsxpt0e9zgkhfwxzjs4nw99v9nskjktwfv0ceyekcazut4edj0vra35psracq200zp6zef5hg45v5xjcpcgagx047yx5w5vxx9qgj9cgfgruawz5xdd83r87j2mt8r5n0js57zwsawvj95tpezxeqhv2mq67356m6t53aduk0yywlqwysh93vuxwaaze4w2qx5xjvyyqhzymq7r3z4tneckkw34vdh2kc8dwpc0r7x8lxj4z4l286pl3djn4zw6nz9z26p4x8p5jlcgq3rgnrql3yemhw22l05td42c5q0q99f2ccrzw89uf7knp3uasljlfpu5npshx4e8jj6hzu7wgeqtzxn7kzugnmj6mv3sfq4wn2f6x78d95pnx3u3jyf4qfh240kyxc40ffz5np5eavtfskhfv9w55jzr9u9c09mrqvcjku84vuvvcjcedeq0wsyrv9khkxhaddvrgusdyw4x3c992pxgqwdzsadegsxjs4rh6y6s26jvnu68qauf9saevzgs3jug5nhty4y428zh03yea34yemjfkl6kp9w3y7hv9qgxz9eycg3xz99tkju03q3emy5ujzw8pdz8g3p30h02vfpx0zt6ug345efj4rh68n49nqrt0fkpljnvrguppegs9k9gyp8j3pqshpd8pyt65thyjsa4y6pxmx7ly77g255n630938rcyqrfq6pjd4q50f24rrnsfyfxqfq7mswdkptm482n9h8swersxk7c9w5wn423njmsmf6s490hga85uddkg2arnut4qe7hgsfu09kqxxzkzfdhq3a63e0kyx9y0v0eylxt55ywnp7tcq4v250752h2hpc8x2kwhjpq0mp9dt0wvezlkk2f89gf86ryuufj3uppvz28rg05wzsr844q4s3ynfr40ve8s948md6v5e4tzk0fxjapfj6vjn9ss2dux32z07fqjggx5dh35a6y3dgrgvcqs4xeyde8p24w5tyk4x6ra3zq2nsvnugxr3vtut9vad2tpq4yjwg3pw9ahjf3mpcsu4jsnp5yfmvmzsh0ypws9pcgfzrna64q2ccekdphcuc4xvpxntyjqees9jn2weemt3vlwd7fxaqxa3sq7almdd9gcjukgseq4quey5gkan2uh8fepvwpz489865yl8d23k43kj3l3dc2uazplyd83saetjl2e86kfxguvgcshwsjgzgj3yju9953krzkwa7lkeuxw6a5p42n2esrg8cyape26j5jetss0sxc0cxcfpqvnf9dzfg0jpkpwtre2qejsqurwqyenqgkdnuuwu4twvpnjndhtdfwmurgyavryfvuznqzgast2sp53asg63zr4cl9yyl3xqvecfx4sly6e3y3lv9sk5tj5up8c2xe6j4zlaask7c58ufpwg2puqtutuqae2tqf0z5hau28zckqjveuwslfh33ppjp2sftkk4wt2j42uz5azqnr0g8q84ywrqy6j8tc3jawq3j904utlrhxhegz6te3deq5g2vlzvvew63zpyudsh2gqc9xed55982gjsejruy4y9vugnx05m86d3459rzgzdrspez6ugryt6z0rr93tq4g4hevkty8g5ahq73dklggevuf8jy7nsc5c42fc4yqqd87tm8qaww2mu6d3w8dj2g6dpy73kezqzgrwflzzw84xz5nad5vdquka4z43w4zlff0ydynzlz';
const _sig =
    'Nci8X9UsTJotDAN16dQB43lA8mdLlzmpI2FrsH+xNMdNJIYirGXv+M3HhHRi3LBddJI1LvrhEjJUtA2NjYQGCA==';
final _client = base64Encode(List<int>.filled(32, 7));

Future<SealedPsk> _seal(DesktopPskSealer sealer, {String sig = _sig}) =>
    sealer.seal(
      nodeId: _nodeId,
      nodeWgPublicKey: _nodeWg,
      clientWgPublicKey: _client,
      pskRecipient: _recipient,
      pskRecipientSig: sig,
    );

DesktopPskSealer _fake(
  SealHelperResult result, {
  List<String>? inputs,
  String? helper = '/app/erebrus-seal',
}) => DesktopPskSealer(
  findHelper: () async => helper,
  runHelper: (exe, input) async {
    inputs?.add(input);
    return result;
  },
);

Matcher _blocked(String text) => isA<PqBlockedException>()
    .having((e) => e.reason, 'reason', PqReason.pqUnavailable)
    .having((e) => e.message, 'message', contains(text));

void main() {
  group('DesktopPskSealer', () {
    test('sends only the public values and returns the sealed key', () async {
      final inputs = <String>[];
      final sealer = _fake((
        exitCode: 0,
        stdout: '{"psk":"cHNr","sealed":"c2VhbGVk"}\n',
      ), inputs: inputs);
      final out = await _seal(sealer);
      expect(out.psk, 'cHNr');
      expect(out.sealed, 'c2VhbGVk');
      expect(jsonDecode(inputs.single), {
        'nodeId': _nodeId,
        'nodeWgPublicKey': _nodeWg,
        'clientWgPublicKey': _client,
        'pskRecipient': _recipient,
        'pskRecipientSig': _sig,
      });
    });

    test('fails closed when the helper reports an error', () async {
      final sealer = _fake((
        exitCode: 1,
        stdout: '{"error":"erebruspq: recipient signature does not verify"}',
      ));
      await expectLater(_seal(sealer), throwsA(_blocked('does not verify')));
    });

    test('fails closed on a failing exit or a missing key', () async {
      for (final result in [
        (exitCode: 1, stdout: '{"psk":"cHNr","sealed":"c2VhbGVk"}'),
        (exitCode: 0, stdout: 'not json'),
        (exitCode: 0, stdout: '{"psk":"cHNr"}'),
        (exitCode: 0, stdout: ''),
      ]) {
        await expectLater(
          _seal(_fake(result)),
          throwsA(isA<PqBlockedException>()),
          reason: result.toString(),
        );
      }
    });

    test('reports a build without the helper', () async {
      final sealer = _fake((exitCode: 0, stdout: ''), helper: null);
      await expectLater(
        _seal(sealer),
        throwsA(_blocked('no post-quantum bridge')),
      );
    });

    test('turns a helper that cannot run into a blocked seal', () async {
      final sealer = DesktopPskSealer(
        findHelper: () async => '/app/erebrus-seal',
        runHelper: (exe, input) =>
            Future.error(const ProcessException('erebrus-seal', [])),
      );
      await expectLater(_seal(sealer), throwsA(_blocked('SEAL_FAILED')));
    });

    test('PskSealer routes to the desktop sealer', () async {
      final sealer = PskSealer(
        useHelper: true,
        desktop: _fake((
          exitCode: 0,
          stdout: '{"psk":"cHNr","sealed":"c2VhbGVk"}',
        )),
      );
      final out = await sealer.seal(
        nodeId: _nodeId,
        nodeWgPublicKey: _nodeWg,
        clientWgPublicKey: _client,
        pskRecipient: _recipient,
        pskRecipientSig: _sig,
      );
      expect(out.psk, 'cHNr');
    });
  });

  // Builds the real helper for this host and seals through a pipe, as the
  // Windows and Linux apps do.
  group('erebrus-seal helper', () {
    String? helper;
    String? skip;

    setUpAll(() async {
      final go = await Process.run('go', ['version']).then(
        (r) => r.exitCode == 0,
        onError: (_) => false,
      );
      if (!go) {
        skip = 'Go is not installed';
        return;
      }
      final dir = await Directory.systemTemp.createTemp('erebrus-seal-');
      addTearDown(() => dir.delete(recursive: true));
      final out = p.join(
        dir.path,
        Platform.isWindows ? 'erebrus-seal.exe' : 'erebrus-seal',
      );
      final build = await Process.run(
        'go',
        ['build', '-o', out, './cmd/erebrus-seal'],
        workingDirectory: p.join(Directory.current.path, 'native', 'erebruspq'),
        environment: {'CGO_ENABLED': '0'},
      );
      expect(build.exitCode, 0, reason: '${build.stderr}');
      helper = out;
    });

    test('seals for a signed recipient', () async {
      if (skip != null) return markTestSkipped(skip!);
      final out = await _seal(DesktopPskSealer(findHelper: () async => helper));
      expect(base64Decode(out.psk), hasLength(32));
      expect(out.sealed, isNotEmpty);
      expect(out.sealed.contains(out.psk), isFalse);
    });

    test('refuses a recipient whose signature does not verify', () async {
      if (skip != null) return markTestSkipped(skip!);
      final bad = _sig.replaceRange(3, 4, _sig[3] == 'A' ? 'B' : 'A');
      await expectLater(
        _seal(DesktopPskSealer(findHelper: () async => helper), sig: bad),
        throwsA(_blocked('SEAL_FAILED')),
      );
    });
  });
}

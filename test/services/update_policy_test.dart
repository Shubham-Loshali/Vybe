import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vybe/constants/version.dart';
import 'package:vybe/services/update_manager.dart';

void main() {
  test('rollout blocks older versions without disabling 10.6.11 or future builds', () {
    final policy = jsonDecode(
      File('workers/update-policy/check.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final fallbackPolicy = jsonDecode(File('check.json').readAsStringSync());
    expect(fallbackPolicy, policy);
    final target = policy['version'] as String;
    expect(target, '10.6.11');
    // A local QA build can be newer than the last published update.
    expect(isLatestVersionHigher(appVersion, target), isFalse);
    expect(policy['force_shutdown'], isFalse);
    for (final build in [
      'v10.6.3+206',
      'v10.6.4+207',
      'v10.6.5+208',
      'v10.6.6+217',
      'v10.6.7+214',
      'v10.6.8+218',
      'v10.6.9+219',
      'v10.6.10+220',
    ]) {
      expect(isLatestVersionHigher(build, target), isTrue, reason: build);
    }
    expect(isLatestVersionHigher('10.6.12', target), isFalse);
    expect(isLatestVersionHigher('v10.6.11+221', target), isFalse);
    expect(isLatestVersionHigher('10.6.11', target), isFalse);
    expect(policy['minimum_version'], target);
    for (var patch = 0; patch <= 10; patch++) {
      final older = '10.6.$patch';
      expect(policy['blocked_versions'], contains(older));
      expect(isLatestVersionHigher(older, target), isTrue);
    }
    expect(policy['blocked_versions'], isNot(contains(target)));
    for (final name in ['url', 'arm64url', 'companion_url']) {
      expect(Uri.parse(policy[name] as String).scheme, 'https');
      expect(policy[name], contains('/v$target/'));
    }
    expect(
      policy['url'],
      'https://github.com/Shubham-Loshali/Vybe/releases/download/v$target/Vybe.apk',
    );
    expect(
      policy['announcementurl'],
      'https://github.com/Shubham-Loshali/Vybe/releases/tag/v$target',
    );
    expect(policy['arm64url'], policy['url']);
    expect(policy['companion_url'], endsWith('/companion/Vybe.apk'));
    expect(
      Uri.parse(policy['companion_url'] as String).host,
      'vybe.shubham-loshali18.workers.dev',
    );
  });
}

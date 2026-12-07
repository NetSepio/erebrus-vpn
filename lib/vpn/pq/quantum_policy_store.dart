import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'pq_models.dart';

/// The last workspace quantum policy (C3) the gateway sent, kept across
/// restarts. When a refresh fails the cached copy stays in force and [stale]
/// is set (POLICY_STALE): stale never means weaker.
class QuantumPolicyStore {
  QuantumPolicyStore({Future<SharedPreferences> Function()? prefs, this.publishNative})
    : _prefs = prefs ?? SharedPreferences.getInstance;

  final Future<void> Function(bool required)? publishNative;

  static const _key = 'pq.policy.v1';
  final Future<SharedPreferences> Function() _prefs;

  final policy = QuantumPolicy.defaults.obs;

  /// The cached policy could not be refreshed and is being enforced as is.
  final stale = false.obs;

  bool _loaded = false;
  Future<void>? _loading;

  /// Reads the cache once. Every caller, the first or a concurrent one,
  /// returns only after the cached policy is in force. The shared future is
  /// kept only while the read runs: a finished one would still complete in
  /// the zone that created it, which a later caller may not share.
  Future<void> load() async {
    if (_loaded) return;
    await (_loading ??= _load().then((_) { _loaded = true; }).whenComplete(() {
      _loading = null;
    }));
  }

  Future<void> _load() async {
    try {
      final raw = (await _prefs()).getString(_key);
      if (raw != null && raw.isNotEmpty) {
        policy.value = QuantumPolicy.fromJson(
          (jsonDecode(raw) as Map).cast<String, dynamic>(),
        );
      }
    } catch (e) {
      debugPrint('[PQ] cached policy unreadable (${e.runtimeType})');
      // An unreadable cache must not quietly become "preferred".
      policy.value = QuantumPolicy.fromJson(const {});
      stale.value = true;
    }
    // main() awaits this before the first frame, so a failed native write
    // must not throw: the app would never start. The policy stays in force
    // here and is marked stale. Every successful refresh publishes it again.
    try {
      await publishNative?.call(policy.value.isRequired);
    } catch (e) {
      debugPrint('[PQ] could not publish the extension policy (${e.runtimeType})');
      stale.value = true;
    }
  }

  /// Forgets the cached policy after the saved tunnel profile is gone. The
  /// next account's policy comes from its own profile. A delete that does not
  /// stick leaves the cached policy and the extension flag alone, so a
  /// leftover classical profile is not treated as allowed.
  Future<void> clear() async {
    await load();
    if (!await _remove()) {
      stale.value = true;
      return;
    }
    policy.value = QuantumPolicy.defaults;
    stale.value = false;
    try {
      await publishNative?.call(false);
    } catch (e) {
      debugPrint('[PQ] could not relax the extension policy (${e.runtimeType})');
      stale.value = true;
    }
  }

  Future<bool> _remove() async {
    try {
      return await (await _prefs()).remove(_key);
    } catch (e) {
      debugPrint('[PQ] policy cache not removed (${e.runtimeType})');
      return false;
    }
  }

  Future<bool> _write(QuantumPolicy value) async {
    try {
      await (await _prefs()).setString(_key, jsonEncode(value.toJson()));
      return true;
    } catch (e) {
      debugPrint('[PQ] policy cache write failed (${e.runtimeType})');
      return false;
    }
  }

  /// Applies a policy the gateway just returned. A profile without
  /// `quantum_policy` (an older gateway, or a partial response) refreshes
  /// nothing: the cached policy stays in force and is marked stale, so a
  /// cached `required` never quietly becomes `preferred`. With no cache that
  /// is the defaults.
  ///
  /// A weaker policy is written here before the extension is told it may
  /// open. If that native write fails, the previous required policy is put
  /// back so On Demand cannot run classical while this process still
  /// requires a sealed key.
  Future<void> apply(QuantumPolicy? fresh) async {
    await load();
    if (fresh == null) {
      stale.value = true;
      return;
    }
    if (!fresh.isRequired && policy.value.isRequired) {
      final previous = policy.value;
      if (!await _write(fresh)) {
        stale.value = true;
        return;
      }
      try {
        await publishNative?.call(false);
      } catch (e) {
        debugPrint('[PQ] could not relax the extension policy (${e.runtimeType})');
        await _write(previous);
        try {
          await publishNative?.call(true);
        } catch (_) {}
        stale.value = true;
        return;
      }
      policy.value = fresh;
      stale.value = false;
      return;
    }
    if (fresh.isRequired) policy.value = fresh;
    var published = true;
    try {
      await publishNative?.call(fresh.isRequired);
    } catch (e) {
      published = false;
      debugPrint('[PQ] could not publish the extension policy (${e.runtimeType})');
    }
    policy.value = fresh;
    if (!await _write(fresh)) {
      stale.value = true;
      return;
    }
    stale.value = !published;
  }

  /// Fetches the policy; on any failure keeps the cached one and marks it
  /// stale. Returns the policy now in force.
  Future<QuantumPolicy> refresh(
    Future<QuantumPolicy?> Function() fetch, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    await load();
    try {
      await apply(await fetch().timeout(timeout));
    } catch (e) {
      debugPrint('[PQ] policy refresh failed (${e.runtimeType}); $_staleNote');
      stale.value = true;
    }
    return policy.value;
  }

  static const _staleNote =
      '${PqReason.policyStale}: enforcing the cached policy';
}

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
  QuantumPolicyStore({Future<SharedPreferences> Function()? prefs})
    : _prefs = prefs ?? SharedPreferences.getInstance;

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
    await (_loading ??= _load().whenComplete(() {
      _loaded = true;
      _loading = null;
    }));
  }

  Future<void> _load() async {
    try {
      final raw = (await _prefs()).getString(_key);
      if (raw == null || raw.isEmpty) return;
      policy.value = QuantumPolicy.fromJson(
        (jsonDecode(raw) as Map).cast<String, dynamic>(),
      );
    } catch (e) {
      debugPrint('[PQ] cached policy unreadable (${e.runtimeType})');
      // An unreadable cache must not quietly become "preferred".
      policy.value = QuantumPolicy.fromJson(const {});
      stale.value = true;
    }
  }

  /// Applies a policy the gateway just returned. A profile without
  /// `quantum_policy` (an older gateway, or a partial response) refreshes
  /// nothing: the cached policy stays in force and is marked stale, so a
  /// cached `required` never quietly becomes `preferred`. With no cache that
  /// is the defaults.
  Future<void> apply(QuantumPolicy? fresh) async {
    await load();
    if (fresh == null) {
      stale.value = true;
      return;
    }
    policy.value = fresh;
    stale.value = false;
    try {
      await (await _prefs()).setString(_key, jsonEncode(fresh.toJson()));
    } catch (e) {
      debugPrint('[PQ] policy cache write failed (${e.runtimeType})');
    }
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

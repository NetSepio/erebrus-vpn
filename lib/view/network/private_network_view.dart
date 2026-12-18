import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../theme/app_theme.dart';
import '../../theme/premium_widgets.dart';
import '../../vpn/gateway_controller.dart';
import '../../vpn/private_network_controller.dart';
import '../../vpn/private_network_models.dart';
import '../../vpn/private_network_share.dart';
import '../../vpn/vpn_models.dart';
import '../home/nodes_empty_panel.dart';

/// Workspace networks, members, and services. Hidden while the flag is off.
class PrivateNetworkView extends StatefulWidget {
  const PrivateNetworkView({super.key});

  @override
  State<PrivateNetworkView> createState() => _PrivateNetworkViewState();
}

class _PrivateNetworkViewState extends State<PrivateNetworkView> {
  Worker? _orgsWorker;

  PrivateNetworkController get _controller =>
      Get.find<PrivateNetworkController>();

  @override
  void initState() {
    super.initState();
    if (!_controller.enabled) return;
    if (Get.isRegistered<GatewayController>()) {
      _orgsWorker = ever<List<VpnOrg>>(
        Get.find<GatewayController>().orgs,
        (_) => _load(),
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _orgsWorker?.dispose();
    super.dispose();
  }

  List<String> _orgIds() {
    if (!Get.isRegistered<GatewayController>()) return const [];
    return [
      for (final org in Get.find<GatewayController>().orgs)
        if (org.id != null && org.id!.isNotEmpty) org.id!,
    ];
  }

  Future<void> _load() async {
    if (!_controller.enabled) return;
    await _controller.loadNetworks(_orgIds());
  }

  @override
  Widget build(BuildContext context) {
    if (!_controller.enabled) return const SizedBox.shrink();
    return Scaffold(
      backgroundColor: AppColors.bg,
      body: SafeArea(
        bottom: false,
        child: ListView(
          physics: const ClampingScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(22, 14, 22, 28),
          children: [
            Text(
              'Networks',
              style: grotesk(
                size: 24,
                weight: FontWeight.w600,
                letterSpacing: -0.48,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Workspace networks. $kPrivateNetworkPathText. '
              'A node status is not a check that a service works.',
              style: grotesk(
                size: 13,
                weight: FontWeight.w400,
                color: AppColors.textTertiary,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 18),
            Obx(() => _body()),
            const SizedBox(height: 18),
            _ShareControl(controller: _controller),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    final selected = _controller.selected.value;
    if (selected != null) {
      return _NetworkDetail(
        network: selected,
        opening: _controller.opening.value,
        error: _controller.detailError.value,
        onBack: _controller.closeDetail,
        onRetry: () => _controller.openNetwork(selected.orgId, selected.id),
      );
    }
    if (_controller.loading.value && _controller.networks.isEmpty) {
      return const NodesEmptyPanel(
        title: 'Loading networks',
        subtitle: 'Asking the gateway for workspace networks.',
        loading: true,
      );
    }
    final error = _controller.errorMessage.value;
    if (error != null && _controller.networks.isEmpty) {
      return NodesEmptyPanel(
        title: 'Could not load networks',
        subtitle: error,
        onRetry: _load,
      );
    }
    if (_orgIds().isEmpty) {
      return NodesEmptyPanel(
        title: 'No organization yet',
        subtitle:
            'Private networks appear after you join a workspace. '
            'Internet VPN is unchanged.',
        onRetry: _load,
        actionLabel: 'REFRESH',
      );
    }
    if (_controller.networks.isEmpty) {
      return NodesEmptyPanel(
        title: 'No private networks',
        subtitle:
            'This workspace has no networks yet. '
            'Internet connect and disconnect stay the same.',
        onRetry: _load,
        actionLabel: 'REFRESH',
      );
    }
    return Column(
      children: [
        for (final network in _controller.networks) ...[
          _NetworkCard(
            network: network,
            onTap: () => _controller.selectListed(network),
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}

class _NetworkCard extends StatelessWidget {
  const _NetworkCard({required this.network, required this.onTap});

  final PrivateNetwork network;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cidr = network.displayCidr;
    return SurfaceCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      child: Row(
        children: [
          const Icon(
            Icons.hub_outlined,
            size: 20,
            color: AppColors.textSecondary,
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  network.name.isEmpty ? network.dnsLabel : network.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: grotesk(size: 14.5, weight: FontWeight.w500),
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    if (network.dnsLabel.isNotEmpty) network.dnsLabel,
                    ?cidr,
                    if (network.status.isNotEmpty) 'record ${network.status}',
                  ].join(' · '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: grotesk(
                    size: 11.5,
                    weight: FontWeight.w400,
                    color: AppColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const Icon(
            Icons.chevron_right,
            size: 18,
            color: AppColors.textSecondary,
          ),
        ],
      ),
    );
  }
}

class _NetworkDetail extends StatelessWidget {
  const _NetworkDetail({
    required this.network,
    required this.opening,
    required this.error,
    required this.onBack,
    required this.onRetry,
  });

  final PrivateNetwork network;
  final bool opening;
  final String? error;
  final VoidCallback onBack;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onBack,
          child: Row(
            children: [
              const Icon(Icons.arrow_back, size: 18, color: AppColors.accent),
              const SizedBox(width: 6),
              Text(
                'All networks',
                style: grotesk(
                  size: 13.5,
                  weight: FontWeight.w600,
                  color: AppColors.accent,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Text(
          network.name.isEmpty ? 'Network' : network.name,
          style: grotesk(size: 18, weight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Text(
          _summary(network),
          style: grotesk(
            size: 12.5,
            weight: FontWeight.w400,
            color: AppColors.textTertiary,
            height: 1.4,
          ),
        ),
        if (opening) ...[
          const SizedBox(height: 14),
          const LinearProgressIndicator(
            minHeight: 2,
            color: AppColors.accent,
            backgroundColor: AppColors.surface,
          ),
        ],
        if (error != null) ...[
          const SizedBox(height: 12),
          NodesEmptyPanel(
            title: 'Could not refresh this network',
            subtitle: error!,
            onRetry: onRetry,
          ),
        ],
        const SizedBox(height: 18),
        const SectionLabel('MEMBERS'),
        const SizedBox(height: 9),
        if (network.members.isEmpty)
          const _EmptyLine('No members in this record.')
        else
          SurfaceCard(
            padding: EdgeInsets.zero,
            clip: true,
            child: Column(
              children: [
                for (var i = 0; i < network.members.length; i++) ...[
                  if (i > 0) const _Hairline(),
                  _MemberRow(member: network.members[i]),
                ],
              ],
            ),
          ),
        const SizedBox(height: 18),
        const SectionLabel('SERVICES'),
        const SizedBox(height: 9),
        if (network.services.isEmpty)
          const _EmptyLine('No services in this record.')
        else
          SurfaceCard(
            padding: EdgeInsets.zero,
            clip: true,
            child: Column(
              children: [
                for (var i = 0; i < network.services.length; i++) ...[
                  if (i > 0) const _Hairline(),
                  _ServiceRow(network: network, service: network.services[i]),
                ],
              ],
            ),
          ),
        if (network.grants.isNotEmpty) ...[
          const SizedBox(height: 18),
          const SectionLabel('GRANTS'),
          const SizedBox(height: 9),
          SurfaceCard(
            padding: EdgeInsets.zero,
            clip: true,
            child: Column(
              children: [
                for (var i = 0; i < network.grants.length; i++) ...[
                  if (i > 0) const _Hairline(),
                  _GrantRow(grant: network.grants[i]),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  String _summary(PrivateNetwork network) {
    final parts = <String>[
      kPrivateNetworkPathText,
      if (network.dnsLabel.isNotEmpty) network.dnsLabel,
      if (network.displayCidr != null) network.displayCidr!,
      if (network.nodePeerId.isNotEmpty) 'peer ${network.nodePeerId}',
      if (network.policyVersion != null) 'policy ${network.policyVersion}',
      if (network.status.isNotEmpty) 'record ${network.status}',
    ];
    return parts.join(' · ');
  }
}

class _MemberRow extends StatelessWidget {
  const _MemberRow({required this.member});
  final PrivateNetworkMember member;

  @override
  Widget build(BuildContext context) {
    final title = member.displayName.isEmpty
        ? (member.dnsLabel.isEmpty ? member.id : member.dnsLabel)
        : member.displayName;
    final tunnel = member.displayTunnel;
    final detail = [
      if (member.principalType.isNotEmpty) member.principalType,
      if (member.state.isNotEmpty) member.state,
      if (member.dnsLabel.isNotEmpty) member.dnsLabel,
      ?tunnel,
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: grotesk(size: 14.5, weight: FontWeight.w500)),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              detail,
              style: grotesk(
                size: 11.5,
                weight: FontWeight.w400,
                color: AppColors.textMuted,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ServiceRow extends StatelessWidget {
  const _ServiceRow({required this.network, required this.service});

  final PrivateNetwork network;
  final PrivateNetworkService service;

  @override
  Widget build(BuildContext context) {
    final address = service.displayAddress(network.dnsLabel);
    final grant = grantApplyStatusForService(network, service.id);
    final meta = [
      if (service.protocol.isNotEmpty) service.protocol,
      if (service.port != null) '${service.port}',
      if (service.visibility.isNotEmpty) service.visibility,
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            service.name.isEmpty ? service.dnsLabel : service.name,
            style: grotesk(size: 14.5, weight: FontWeight.w500),
          ),
          if (meta.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              meta,
              style: grotesk(
                size: 11.5,
                weight: FontWeight.w400,
                color: AppColors.textMuted,
              ),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            address,
            style: mono(
              size: 12,
              weight: FontWeight.w500,
              color: AppColors.textPrimary,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            kPrivateNetworkPathText,
            style: grotesk(
              size: 11.5,
              weight: FontWeight.w400,
              color: AppColors.textTertiary,
            ),
          ),
          if (grant != null) ...[
            const SizedBox(height: 2),
            Text(
              'Grant status: $grant',
              style: mono(size: 11, color: AppColors.textSecondary),
            ),
          ],
        ],
      ),
    );
  }
}

class _GrantRow extends StatelessWidget {
  const _GrantRow({required this.grant});
  final PrivateNetworkGrant grant;

  @override
  Widget build(BuildContext context) {
    final status = grant.applyStatus;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            grant.id.isEmpty ? 'Grant' : grant.id,
            style: mono(size: 12, weight: FontWeight.w500),
          ),
          const SizedBox(height: 2),
          Text(
            status == null ? 'No apply status' : 'Grant status: $status',
            style: grotesk(
              size: 11.5,
              weight: FontWeight.w400,
              color: AppColors.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}

class _ShareControl extends StatefulWidget {
  const _ShareControl({required this.controller});
  final PrivateNetworkController controller;

  @override
  State<_ShareControl> createState() => _ShareControlState();
}

class _ShareControlState extends State<_ShareControl> {
  final _cidr = TextEditingController();
  final _port = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _cidr.dispose();
    _port.dispose();
    super.dispose();
  }

  void _share() {
    try {
      widget.controller.shareOne(peerCidr: _cidr.text, portText: _port.text);
      final saved = widget.controller.share.value;
      setState(() {
        _error = saved == null
            ? 'Private networks are off, so nothing is shared.'
            : null;
      });
    } on PrivateNetworkShareException catch (e) {
      setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SurfaceCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SectionLabel('SHARE ONE PORT'),
          const SizedBox(height: 8),
          Text(
            'Off until you set one peer CIDR and one port. '
            'Nothing is shared by default. Applies on the next connect.',
            style: grotesk(
              size: 12.5,
              weight: FontWeight.w400,
              color: AppColors.textTertiary,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _cidr,
            autocorrect: false,
            decoration: const InputDecoration(hintText: '100.64.0.9/32'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _port,
            autocorrect: false,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(hintText: '8080'),
          ),
          const SizedBox(height: 12),
          Obx(() {
            final share = widget.controller.share.value;
            final active = share == null
                ? 'Not shared'
                : 'Sharing ${share.peerCidr} on port ${share.port}. '
                      '$kPrivateNetworkPathText. Applies on the next connect.';
            return Text(
              active,
              style: grotesk(
                size: 12.5,
                weight: FontWeight.w500,
                color: share == null
                    ? AppColors.textMuted
                    : AppColors.textPrimary,
              ),
            );
          }),
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(_error!, style: grotesk(size: 12.5, color: AppColors.danger)),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              GestureDetector(
                onTap: _share,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    'SHARE',
                    style: mono(
                      size: 12,
                      weight: FontWeight.w600,
                      color: AppColors.onAccent,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Obx(() {
                if (widget.controller.share.value == null) {
                  return const SizedBox.shrink();
                }
                return GestureDetector(
                  onTap: () {
                    widget.controller.clearShare();
                    setState(() => _error = null);
                  },
                  child: Text(
                    'Stop sharing',
                    style: grotesk(
                      size: 13,
                      weight: FontWeight.w600,
                      color: AppColors.textSecondary,
                    ),
                  ),
                );
              }),
            ],
          ),
        ],
      ),
    );
  }
}

class _EmptyLine extends StatelessWidget {
  const _EmptyLine(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: grotesk(
        size: 13,
        weight: FontWeight.w400,
        color: AppColors.textMuted,
      ),
    );
  }
}

class _Hairline extends StatelessWidget {
  const _Hairline();

  @override
  Widget build(BuildContext context) =>
      Container(height: 1, color: AppColors.strokeSoft);
}

import 'package:material_ui/material_ui.dart';

import '../services/device_connect_models.dart';
import '../services/device_connect_service.dart';

/// Opens the nearby-device and remote-control sheet.
Future<void> showDevicesSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withValues(alpha: 0.6),
    builder: (_) => const DevicesSheet(),
  );
}

class DevicesSheet extends StatefulWidget {
  const DevicesSheet({super.key});

  @override
  State<DevicesSheet> createState() => _DevicesSheetState();
}

class _DevicesSheetState extends State<DevicesSheet> {
  String? _selectedId;
  String? _busyAction;

  DeviceConnectService get _service => DeviceConnectService.instance;

  Future<void> _pair(RemoteDevice device) async {
    if (_busyAction != null) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busyAction = 'pair:${device.id}');
    final paired = await _service.pairDevice(device);
    if (!mounted) return;
    setState(() {
      _busyAction = null;
      if (paired) _selectedId = device.id;
    });
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          paired
              ? 'Paired with ${device.name}'
              : 'Could not pair with ${device.name}',
        ),
      ),
    );
  }

  Future<void> _sendCommand(RemoteDevice device, String action) async {
    if (_busyAction != null) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busyAction = 'command:${device.id}:$action');
    final sent = await _service.sendCommand(device, action);
    if (!mounted) return;
    setState(() => _busyAction = null);
    if (!sent) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not reach ${device.name}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mediaQuery = MediaQuery.of(context);
    final surface = theme.colorScheme.surface;
    final service = _service;

    return Padding(
      padding: EdgeInsets.only(bottom: mediaQuery.viewInsets.bottom),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: mediaQuery.size.height * 0.85),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: 10),
                Container(
                  width: 42,
                  height: 4,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.onSurfaceVariant.withValues(
                      alpha: 0.4,
                    ),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 8, 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.devices_rounded,
                        color: theme.colorScheme.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Devices',
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            Text(
                              'This device: ${service.deviceName}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    key: const Key('devices-sheet'),
                    padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                    child: !service.isSupported
                        ? _buildMessage(
                            context,
                            Icons.devices_other_rounded,
                            'Devices are available on the Pulse Studio desktop '
                            'and mobile apps.',
                          )
                        : ValueListenableBuilder<int>(
                            valueListenable: service.stateRevision,
                            builder: (context, _, _) =>
                                _buildLanContent(context, service),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLanContent(BuildContext context, DeviceConnectService service) {
    final theme = Theme.of(context);
    if (!service.spotifyConnectControlEnabled) {
      return _buildMessage(
        context,
        Icons.power_settings_new_rounded,
        'Turn on Spotify Connect control in Settings → Apps and devices to '
        'find and control nearby devices.',
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!service.localDeviceVisibilityEnabled)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              'This device is not advertising itself to other devices. Turn on '
              'Local device visibility in Settings → Apps and devices to appear '
              'nearby.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ValueListenableBuilder<List<RemoteDevice>>(
          valueListenable: service.devices,
          builder: (context, devices, _) {
            if (devices.isEmpty) {
              return _buildMessage(
                context,
                Icons.wifi_tethering_rounded,
                'Looking for nearby devices…\nOpen Pulse Studio on another '
                'device connected to the same Wi-Fi or ethernet.',
              );
            }
            RemoteDevice? selected;
            for (final device in devices) {
              if (device.id == _selectedId) {
                selected = device;
                break;
              }
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final device in devices)
                  _buildDeviceTile(context, device, device.id == selected?.id),
                if (selected != null) ...[
                  const SizedBox(height: 16),
                  _buildRemoteControls(context, selected),
                ],
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildDeviceTile(
    BuildContext context,
    RemoteDevice device,
    bool selected,
  ) {
    final theme = Theme.of(context);
    final pairing = _busyAction == 'pair:${device.id}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: selected
            ? theme.colorScheme.primary.withValues(alpha: 0.12)
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(16),
        child: ListTile(
          key: Key('device-tile-${device.id}'),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          leading: Icon(
            device.isPaired ? Icons.link_rounded : Icons.speaker_group_rounded,
          ),
          title: Text(
            device.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: pairing
              ? ValueListenableBuilder<String?>(
                  valueListenable: _service.pairingCode,
                  builder: (context, code, _) => Text(
                    code == null
                        ? 'Waiting for approval…'
                        : 'Confirm code $code on the other device',
                    key: const Key('pairing-code-hint'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                )
              : Text(
                  device.isPaired
                      ? 'Paired · ${device.host}'
                      : 'Not paired · ${device.host}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
          trailing: device.isPaired
              ? Icon(
                  Icons.check_circle_rounded,
                  color: theme.colorScheme.primary,
                )
              : TextButton(
                  key: Key('pair-device-${device.id}'),
                  onPressed: _busyAction == null ? () => _pair(device) : null,
                  child: Text(pairing ? 'Pairing…' : 'Pair'),
                ),
          onTap: () => setState(() => _selectedId = device.id),
        ),
      ),
    );
  }

  Widget _buildRemoteControls(BuildContext context, RemoteDevice device) {
    final theme = Theme.of(context);
    final busy = _busyAction != null;
    return Container(
      key: const Key('device-remote-controls'),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.6),
        ),
      ),
      child: Column(
        children: [
          Text(
            'Control ${device.name}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                key: const Key('remote-previous'),
                tooltip: 'Previous',
                iconSize: 32,
                onPressed: busy ? null : () => _sendCommand(device, 'previous'),
                icon: const Icon(Icons.skip_previous_rounded),
              ),
              const SizedBox(width: 12),
              IconButton.filled(
                key: const Key('remote-toggle'),
                tooltip: 'Play / pause',
                iconSize: 32,
                onPressed: busy ? null : () => _sendCommand(device, 'toggle'),
                icon: const Icon(Icons.play_arrow_rounded),
              ),
              const SizedBox(width: 12),
              IconButton(
                key: const Key('remote-next'),
                tooltip: 'Next',
                iconSize: 32,
                onPressed: busy ? null : () => _sendCommand(device, 'next'),
                icon: const Icon(Icons.skip_next_rounded),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildMessage(BuildContext context, IconData icon, String text) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 12),
      child: Column(
        children: [
          Icon(icon, size: 40, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(
            text,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

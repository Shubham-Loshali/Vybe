import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:vybe/services/installation_stats_service.dart';
import 'package:vybe/widgets/custom_bar.dart';
import 'package:vybe/widgets/section_header.dart';

Future<void> showInstallationStatsConsent(BuildContext context) async {
  final service = InstallationStatsService.instance;
  if (!service.allowed || service.consent != null) return;
  final choice = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => AlertDialog(
      title: const Text('Share installation statistics?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Help us count fresh installs, updates and 30-day activity by version on vybe.top. '
              'Vybe sends a random installation ID, app version and install type when you open or return to the app. '
              'This happens once per version, then at most once a day. '
              'The server keeps a hash of the ID, activity times and install type for each version. '
              'No name, email, hardware ID, songs, or listening history is sent. '
              'Network providers still process your IP address to deliver requests. '
              'You can turn this off and request deletion in Settings. '
              'This is optional and does not affect music playback.',
            ),
            TextButton(
              onPressed: () => launchUrl(
                Uri.parse('https://vybe.top/privacy.html'),
                mode: LaunchMode.externalApplication,
              ),
              child: const Text('Read privacy details'),
            ),
          ],
        ),
      ),
      actions: [
        OutlinedButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('No thanks'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('Allow'),
        ),
      ],
    ),
  );
  // Back/dismissal is not consent and does not send any request.
  if (choice != null) await service.setEnabled(choice);
}

class InstallationStatsSettingsSection extends StatefulWidget {
  const InstallationStatsSettingsSection({super.key});
  @override
  State<InstallationStatsSettingsSection> createState() =>
      _InstallationStatsSettingsSectionState();
}

class _InstallationStatsSettingsSectionState
    extends State<InstallationStatsSettingsSection> {
  bool _busy = false;

  Future<void> _change(bool enabled) async {
    if (enabled) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Enable installation statistics?'),
          content: const Text(
            'Share a random installation ID, version and install type to show 30-day activity and updates on vybe.top. '
            'Reports run once per version, then at most daily. No account details or listening history. '
            'The server retains a hash, activity times and version history until you turn this off and deletion succeeds.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Allow'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      await InstallationStatsService.instance.setEnabled(enabled);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final service = InstallationStatsService.instance;
    return AnimatedBuilder(
      animation: service,
      builder: (context, _) => Column(
        children: [
          const SectionHeader(
            title: 'Privacy',
            icon: FluentIcons.shield_24_regular,
          ),
          CustomBar(
            'Installation statistics',
            FluentIcons.data_histogram_24_regular,
            description: !service.allowed
                ? 'Disabled in development builds.'
                : service.deletionPending
                ? 'Off. Record deletion pending; reconnect and reopen the app to retry.'
                : service.consent == null && service.hasLegacyRecord
                ? 'Sharing paused. Choose whether to share version data or delete the previous record.'
                : service.enabled
                ? 'Sharing version, install type and activity with a random ID. Turn off to delete records.'
                : 'Optional. Off until you choose to share. No name, email, or listening history.',
            trailing: Switch(
              value: service.enabled,
              onChanged: _busy || !service.allowed ? null : _change,
            ),
          ),
          if (service.hasLegacyRecord)
            TextButton(
              onPressed: _busy ? null : () => _change(false),
              child: const Text('Delete previous record'),
            ),
          if (service.deletionPending)
            TextButton(
              onPressed: _busy
                  ? null
                  : () async {
                      setState(() => _busy = true);
                      try {
                        await service.sync();
                      } finally {
                        if (mounted) setState(() => _busy = false);
                      }
                    },
              child: const Text('Retry record deletion'),
            ),
          TextButton(
            onPressed: () => launchUrl(
              Uri.parse('https://vybe.top/privacy.html'),
              mode: LaunchMode.externalApplication,
            ),
            child: const Text('Privacy details'),
          ),
        ],
      ),
    );
  }
}

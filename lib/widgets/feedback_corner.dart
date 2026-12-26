import 'package:material_ui/material_ui.dart';
import 'package:vybe/constants/version.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/services/cloud_sync_service.dart';
import 'package:vybe/services/feedback_prompts.dart';
import 'package:vybe/services/feedback_service.dart';
import 'package:vybe/services/settings_manager.dart';
import 'package:vybe/widgets/custom_bar.dart';
import 'package:vybe/widgets/section_header.dart';

class FeedbackSettingsSection extends StatelessWidget {
  const FeedbackSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n!;
    final prompts = FeedbackPrompts.instance;
    return Column(
      children: [
        SectionHeader(title: strings.feedbackTitle, icon: Icons.forum_outlined),
        CustomBar(
          strings.feedbackShare,
          Icons.chat_bubble_outline,
          description: strings.feedbackDescription,
          trailing: const Icon(Icons.chevron_right),
          onTap: () => FeedbackSheet.show(context),
        ),
        ListenableBuilder(
          listenable: prompts,
          builder: (context, _) => CustomBar(
            strings.feedbackReminders,
            Icons.notifications_none,
            description: strings.feedbackFrequency,
            trailing: Switch(
              value: prompts.enabled,
              onChanged: (value) async {
                try {
                  await prompts.setEnabled(value);
                } catch (_) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(strings.feedbackPreferenceError)),
                    );
                  }
                }
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// A small invitation in the feed, never a modal on launch or during playback.
class FeedbackHomeCard extends StatefulWidget {
  const FeedbackHomeCard({super.key});

  @override
  State<FeedbackHomeCard> createState() => _FeedbackHomeCardState();
}

class _FeedbackHomeCardState extends State<FeedbackHomeCard> {
  final _prompts = FeedbackPrompts.instance;
  final _cloud = CloudSyncService.instance;
  late final AppLifecycleListener _lifecycle;
  bool _homeActive = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: _check,
      onPause: _prompts.dismiss,
    );
    _cloud.currentUser.addListener(_check);
    offlineMode.addListener(_check);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // GoRouter keeps inactive tabs mounted. Wait until Home is actually active.
    final active = TickerMode.valuesOf(context).enabled;
    if (active && !_homeActive) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
    }
    _homeActive = active;
  }

  Future<void> _check() async {
    if (!mounted ||
        !_homeActive ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    if (offlineMode.value ||
        !_cloud.isFirebaseConfigured ||
        _cloud.currentUser.value?.emailVerified != true) {
      _prompts.dismiss();
      return;
    }
    try {
      await _prompts.visitHome();
    } catch (_) {
      // A local storage failure should not affect Home.
    }
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _cloud.currentUser.removeListener(_check);
    offlineMode.removeListener(_check);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n!;
    final colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: _prompts,
      builder: (context, _) {
        if (!_prompts.visible) return const SizedBox.shrink();
        return Card(
          margin: const EdgeInsets.symmetric(vertical: 12),
          color: colors.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 6, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _prompts.updated
                            ? strings.feedbackUpdateQuestion
                            : strings.feedbackQuestion,
                        style: Theme.of(context).textTheme.titleMedium
                            ?.copyWith(
                              color: colors.onSecondaryContainer,
                              fontWeight: FontWeight.bold,
                            ),
                      ),
                    ),
                    IconButton(
                      tooltip: strings.feedbackDismiss,
                      onPressed: _prompts.dismiss,
                      icon: Icon(
                        Icons.close,
                        color: colors.onSecondaryContainer,
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    FilledButton(
                      onPressed: () => FeedbackSheet.show(context),
                      child: Text(strings.feedbackProblem),
                    ),
                    TextButton(
                      onPressed: () => FeedbackSheet.show(
                        context,
                        initialKind: FeedbackKind.praise,
                      ),
                      child: Text(strings.feedbackPraise),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class FeedbackSheet extends StatefulWidget {
  const FeedbackSheet({
    super.key,
    this.initialKind = FeedbackKind.problem,
    required this.send,
  });

  final FeedbackKind initialKind;
  final Future<FeedbackResult> Function(FeedbackReport) send;

  static Future<void> show(
    BuildContext context, {
    FeedbackKind initialKind = FeedbackKind.problem,
  }) async {
    final sender = FeedbackSender();
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) =>
          FeedbackSheet(initialKind: initialKind, send: sender.send),
    );
  }

  @override
  State<FeedbackSheet> createState() => _FeedbackSheetState();
}

class _FeedbackSheetState extends State<FeedbackSheet> {
  final _text = TextEditingController();
  late FeedbackKind _kind = widget.initialKind;
  FeedbackArea? _area;
  bool _sending = false;
  FeedbackResult? _result;

  FeedbackReport get _report => FeedbackReport(
    kind: _kind,
    area: _kind == FeedbackKind.problem ? _area : null,
    message: _text.text,
  );

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_sending || !_report.valid) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _sending = true;
      _result = null;
    });
    FeedbackResult result;
    try {
      result = await widget.send(_report);
    } catch (_) {
      result = FeedbackResult.unavailable;
    }
    if (result == FeedbackResult.sent) {
      try {
        await FeedbackPrompts.instance.submitted();
      } catch (_) {
        // A failed local preference write cannot undo a confirmed submission.
      }
    }
    if (!mounted) return;
    setState(() {
      _sending = false;
      _result = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.l10n!;
    final theme = Theme.of(context);
    final color = theme.colorScheme;
    final labels = {
      FeedbackKind.problem: strings.feedbackProblem,
      FeedbackKind.idea: strings.feedbackIdea,
      FeedbackKind.praise: strings.feedbackPraise,
    };
    final areas = {
      FeedbackArea.playback: strings.feedbackPlayback,
      FeedbackArea.bluetooth: strings.feedbackBluetooth,
      FeedbackArea.downloads: strings.feedbackDownloads,
      FeedbackArea.search: strings.search,
      FeedbackArea.other: strings.others,
    };
    final error = switch (_result) {
      FeedbackResult.offline => strings.feedbackOffline,
      FeedbackResult.signIn => strings.feedbackSignIn,
      FeedbackResult.unavailable => strings.feedbackFailed,
      FeedbackResult.unconfirmed => strings.feedbackUnconfirmed,
      _ => null,
    };
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          MediaQuery.viewInsetsOf(context).bottom + 20,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_result == FeedbackResult.sent) ...[
              Icon(Icons.check_circle_outline, size: 48, color: color.primary),
              const SizedBox(height: 14),
              Text(
                strings.feedbackThanks,
                style: theme.textTheme.titleLarge,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: () => Navigator.pop(context),
                child: Text(strings.feedbackDone),
              ),
            ] else ...[
              Text(strings.feedbackTitle, style: theme.textTheme.headlineSmall),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final kind in FeedbackKind.values)
                    ChoiceChip(
                      label: Text(labels[kind]!),
                      selected: _kind == kind,
                      onSelected: _sending
                          ? null
                          : (_) => setState(() {
                              _kind = kind;
                              _result = null;
                            }),
                    ),
                ],
              ),
              if (_kind == FeedbackKind.problem) ...[
                const SizedBox(height: 14),
                Text(strings.feedbackArea, style: theme.textTheme.titleSmall),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final area in FeedbackArea.values)
                      ChoiceChip(
                        label: Text(areas[area]!),
                        selected: _area == area,
                        onSelected: _sending
                            ? null
                            : (_) => setState(() => _area = area),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              TextField(
                controller: _text,
                enabled: !_sending,
                minLines: 3,
                maxLines: 6,
                textCapitalization: TextCapitalization.sentences,
                onChanged: (_) => setState(() => _result = null),
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  counterText:
                      '${_text.text.runes.length}/${FeedbackReport.limit}',
                  errorText: _text.text.runes.length > FeedbackReport.limit
                      ? strings.feedbackTooLong
                      : null,
                  hintMaxLines: 5,
                  hintText: switch (_kind) {
                    FeedbackKind.problem => strings.feedbackBugHint,
                    FeedbackKind.idea => strings.feedbackIdeaHint,
                    FeedbackKind.praise => strings.feedbackPraiseHint,
                  },
                ),
              ),
              Text(
                'Vybe v$appVersion · ${strings.feedbackPrivacy}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: color.onSurfaceVariant,
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 12),
                Semantics(
                  liveRegion: true,
                  child: Text(error, style: TextStyle(color: color.error)),
                ),
              ],
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _sending || !_report.valid ? null : _submit,
                child: Text(
                  _sending ? strings.feedbackSending : strings.feedbackSend,
                ),
              ),
              TextButton(
                onPressed: _sending ? null : () => Navigator.pop(context),
                child: Text(strings.cancel),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

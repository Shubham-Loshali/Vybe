import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:vybe/extensions/l10n.dart';
import 'package:vybe/utilities/media_duration.dart';
import 'package:vybe/widgets/playlist_cube.dart';

String? playlistLength(Iterable tracks) {
  var total = Duration.zero;
  for (final track in tracks) {
    final duration = track is Map ? readMediaDuration(track['duration']) : null;
    if (duration == null) return null;
    total += duration;
  }
  if (total == Duration.zero) return null;
  if (total.inMinutes == 0) return '${total.inSeconds}s';
  final hours = total.inHours;
  final minutes = total.inMinutes.remainder(60);
  return [
    if (hours > 0) '${hours}h',
    if (minutes > 0) '${minutes}min',
  ].join(' ');
}

/// The expanded title lives below the artwork. Keep it in the pinned toolbar
/// only after the cover scrolls away.
class PlaylistDetailBar extends StatelessWidget {
  const PlaylistDetailBar({
    super.key,
    required this.title,
    required this.playlist,
    required this.tint,
    required this.edgeColor,
    required this.onBack,
    required this.onMore,
    required this.icon,
    required this.isArtist,
  });
  final String title;
  final Map playlist;
  final Color tint;
  final Color edgeColor;
  final VoidCallback onBack;
  final VoidCallback? onMore;
  final IconData icon;
  final bool isArtist;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final side = math.min<double>(
      300,
      math.min(size.width * .62, size.height * .43),
    );
    final top = MediaQuery.paddingOf(context).top;
    final theme = Theme.of(context);
    Widget control(IconData icon, String tooltip, VoidCallback action) =>
        Center(
          child: IconButton(
            tooltip: tooltip,
            onPressed: action,
            style: IconButton.styleFrom(
              backgroundColor: Colors.black38,
              foregroundColor: Colors.white,
              minimumSize: const Size.square(38),
              padding: EdgeInsets.zero,
              shape: const CircleBorder(),
            ),
            icon: Icon(icon, size: 23),
          ),
        );
    return SliverAppBar(
      pinned: true,
      automaticallyImplyLeading: false,
      backgroundColor: theme.scaffoldBackgroundColor,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      leadingWidth: 64,
      leading: control(Icons.arrow_back, context.l10n!.back, onBack),
      actions: [
        if (onMore != null)
          SizedBox(
            width: 64,
            child: control(Icons.more_vert, context.l10n!.moreOptions, onMore!),
          ),
      ],
      expandedHeight: side + 38,
      flexibleSpace: LayoutBuilder(
        builder: (context, constraints) {
          final progress =
              ((constraints.maxHeight - top - kToolbarHeight) /
                      (side + 38 - kToolbarHeight))
                  .clamp(0.0, 1.0);
          return Stack(
            fit: StackFit.expand,
            children: [
              Opacity(
                opacity: (progress * 2).clamp(0.0, 1.0),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [tint, edgeColor],
                    ),
                  ),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(0, top + 24, 0, 14),
                    child: Center(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            shape: isArtist
                                ? BoxShape.circle
                                : BoxShape.rectangle,
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black26,
                                blurRadius: 12,
                                offset: Offset(0, 8),
                              ),
                            ],
                          ),
                          child: PlaylistCube(
                            playlist,
                            size: side,
                            cubeIcon: icon,
                            borderRadius: isArtist ? side / 2 : 4,
                            showTypeLabel: false,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (progress < .18)
                Padding(
                  padding: EdgeInsets.fromLTRB(64, top, 64, 0),
                  child: Center(
                    child: Opacity(
                      opacity: 1 - progress / .18,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class PlaylistPill extends StatelessWidget {
  const PlaylistPill(
    this.icon,
    this.label,
    this.onPressed, {
    super.key,
    this.selected = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: 7),
      child: TextButton.icon(
        icon: Icon(icon, size: 18),
        label: Text(
          label,
          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
        ),
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: selected ? Colors.black : colors.onSurface,
          backgroundColor: selected
              ? const Color(0xff1ed760)
              : Color.alphaBlend(
                  colors.onSurface.withValues(alpha: .10),
                  Theme.of(context).scaffoldBackgroundColor,
                ),
          padding: const EdgeInsets.symmetric(horizontal: 11),
          minimumSize: const Size(44, 34),
          shape: const StadiumBorder(),
        ),
      ),
    );
  }
}

import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vybe/utilities/artwork_provider.dart';
import 'package:vybe/widgets/no_artwork_cube.dart';

class PlaylistArtwork extends StatelessWidget {
  const PlaylistArtwork({
    super.key,
    required this.playlistArtwork,
    this.playlistTitle,
    this.cubeIcon = FluentIcons.text_bullet_list_24_filled,
    this.iconSize,
    this.size = 220,
    this.fallback,
  });

  final String? playlistArtwork;
  final String? playlistTitle;
  final IconData cubeIcon;
  final double? iconSize;
  final double size;
  final Widget? fallback;

  Widget _nullArtwork() =>
      fallback ??
      NullArtworkWidget(
        icon: cubeIcon,
        iconSize: iconSize ?? (size * 0.3), // Default to 30% of container size
        size: size,
        title: playlistTitle,
      );

  @override
  Widget build(BuildContext context) {
    final image = playlistArtwork;
    if (image == null || image.trim().isEmpty || image == 'null')
      return _nullArtwork();

    try {
      final provider = ArtworkProvider.get(image);
      return SizedBox(
        width: size,
        height: size,
        child: Image(
          image: provider,
          height: size,
          width: size,
          fit: BoxFit.cover,
          frameBuilder: (context, child, frame, sync) => frame != null || sync
              ? child
              : ColoredBox(
                  color: Theme.of(context).colorScheme.surfaceContainerHigh,
                ),
          errorBuilder: (_, __, ___) => _nullArtwork(),
        ),
      );
    } catch (_) {
      return _nullArtwork();
    }
  }
}

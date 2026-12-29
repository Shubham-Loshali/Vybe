import 'dart:async';

import 'package:material_ui/material_ui.dart';

class MediaActionRow {
  const MediaActionRow(
    this.icon,
    this.label,
    this.onSelect, {
    this.highlight = false,
    this.likedSongs = false,
  });

  final IconData icon;
  final String label;
  final FutureOr<void> Function() onSelect;
  final bool highlight;
  final bool likedSongs;
}

/// Keep the selected item visible while the actions scroll. Run actions from
/// the caller's context after popping so dialogs don't inherit a dead route.
Future<void> showMediaActions({
  required BuildContext context,
  required Widget artwork,
  required String title,
  required String subtitle,
  required List<MediaActionRow> actions,
}) async {
  final action = await showModalBottomSheet<MediaActionRow>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    useRootNavigator: true,
    barrierColor: Colors.black.withValues(alpha: 0.64),
    backgroundColor: const Color(0xff202020),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    clipBehavior: Clip.antiAlias,
    builder: (sheet) {
      final screen = MediaQuery.sizeOf(sheet);
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: screen.height < 530
                ? screen.height * .94
                : (100 + 8 * MediaQuery.textScalerOf(sheet).scale(50)).clamp(
                    0.0,
                    screen.height * .8,
                  ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 10, bottom: 14),
                width: 34,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.white38,
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 15),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: SizedBox.square(dimension: 46, child: artwork),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 16,
                              color: Colors.white,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          if (subtitle.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                color: Color(0xffbcbcbc),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 10),
                  itemCount: actions.length,
                  itemBuilder: (context, index) {
                    final row = actions[index];
                    const green = Color(0xff1ed760);
                    return ListTile(
                      minTileHeight: 50,
                      minLeadingWidth: 24,
                      horizontalTitleGap: 12,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                      ),
                      leading: row.likedSongs
                          ? Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(3),
                                gradient: const LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    Color(0xff5131e6),
                                    Color(0xffafa9ec),
                                    Color(0xffc4f5e8),
                                  ],
                                ),
                              ),
                              child: const Icon(
                                Icons.favorite,
                                color: Colors.white,
                                size: 13,
                              ),
                            )
                          : Icon(
                              row.icon,
                              size: 24,
                              color: row.highlight
                                  ? green
                                  : const Color(0xffbdbdbd),
                            ),
                      title: Text(
                        row.label,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w500,
                          color: Colors.white,
                        ),
                      ),
                      onTap: () => Navigator.pop(sheet, row),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
  if (action != null && context.mounted) await action.onSelect();
}

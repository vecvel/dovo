import 'package:flutter/widgets.dart';

import '../theme/dovo_tokens.dart';

/// An icon tile (or spinner) beside a title with an optional message and footer: the heading of
/// sheets, status cards and notices.
///
/// A title on its own sits centred on the tile, so a heading without a message leaves no empty
/// line under it; with a message the title lines up with the tile's top.
class DovoIconHeading extends StatelessWidget {
  const DovoIconHeading({
    super.key,
    required this.leading,
    required this.title,
    this.message,
    this.footer,
    this.messageGap = 2,
  });

  /// The tile, usually a [DovoIconTile] (or a spinner of the same size).
  final Widget leading;
  final Widget title;
  final Widget? message;

  /// Shown under the message (an action button, say), [DovoSpacing.md] below it.
  final Widget? footer;

  /// The space between title and message.
  final double messageGap;

  @override
  Widget build(BuildContext context) {
    final titleOnly = message == null && footer == null;
    return Row(
      crossAxisAlignment: titleOnly ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: [
        leading,
        const SizedBox(width: DovoSpacing.md),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              title,
              if (message case final message?) ...[SizedBox(height: messageGap), message],
              if (footer case final footer?) ...[const SizedBox(height: DovoSpacing.md), footer],
            ],
          ),
        ),
      ],
    );
  }
}

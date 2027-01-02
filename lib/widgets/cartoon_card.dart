import 'package:flutter/material.dart';
import '../theme/cartoon_theme.dart';

class CartoonCard extends StatelessWidget {
  const CartoonCard({
    super.key,
    required this.child,
    this.color = CartoonTheme.surface,
    this.padding = const EdgeInsets.all(18),
    this.borderRadius = 22,
    this.shadowOffset = 4,
  });

  final Widget child;
  final Color color;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final double shadowOffset;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(color: CartoonTheme.ink, width: 2.5),
        boxShadow: [
          BoxShadow(
            color: CartoonTheme.ink,
            offset: Offset(0, shadowOffset),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(borderRadius - 2),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: padding,
          child: child,
        ),
      ),
    );
  }
}

class BadgePill extends StatelessWidget {
  const BadgePill({
    super.key,
    required this.label,
    this.color = CartoonTheme.purpleSoft,
    this.textColor = CartoonTheme.ink,
    this.icon,
    this.maxLines = 1,
    this.semanticLabel,
  });

  final String label;
  final Color color;
  final Color textColor;
  final IconData? icon;
  final int maxLines;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(maxLines > 1 ? 14 : 999),
        border: Border.all(color: CartoonTheme.ink, width: 1.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: textColor),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              textAlign: TextAlign.center,
              maxLines: maxLines,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w900,
                letterSpacing: 0.4,
                color: textColor,
              ),
            ),
          ),
        ],
      ),
    );
    if (semanticLabel == null) return pill;
    return Semantics(label: semanticLabel, child: ExcludeSemantics(child: pill));
  }
}

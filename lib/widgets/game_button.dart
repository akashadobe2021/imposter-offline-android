import 'package:flutter/material.dart';
import '../services/app_settings.dart';
import '../theme/cartoon_theme.dart';

class GameButton extends StatefulWidget {
  const GameButton({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.color = CartoonTheme.purple,
    this.textColor = Colors.white,
    this.height = 58,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onTap;
  final Color color;
  final Color textColor;
  final double height;

  @override
  State<GameButton> createState() => _GameButtonState();
}

class _GameButtonState extends State<GameButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    final bg = enabled ? widget.color : CartoonTheme.disabledBg;
    final fg = enabled ? widget.textColor : CartoonTheme.disabledFg;
    final offset = _pressed || !enabled ? 1.0 : 5.0;

    return Semantics(
      button: true,
      enabled: enabled,
      label: widget.label,
      excludeSemantics: true,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 80),
        width: double.infinity,
        constraints: BoxConstraints(minHeight: widget.height),
        transform: Matrix4.translationValues(0, _pressed && enabled ? 4 : 0, 0),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: CartoonTheme.ink, width: 2.8),
          boxShadow: [
            BoxShadow(
              color: CartoonTheme.ink,
              offset: Offset(0, offset),
            ),
          ],
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(17),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
            onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
            onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
            onTap: enabled
                ? () {
                    AppSettings.instance.playTap();
                    widget.onTap?.call();
                  }
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(widget.icon, color: fg, size: 22),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      widget.label,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.6,
                        color: fg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

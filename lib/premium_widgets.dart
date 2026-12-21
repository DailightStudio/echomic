import 'package:flutter/material.dart';

import 'ui_colors.dart';
import 'ui_kit.dart';

/// Gold crown plus "프리미엄", the one mark for "paid" (never a lock: a lock
/// means "fixed on" elsewhere in the app).
class PremiumPill extends StatelessWidget {
  const PremiumPill({super.key});

  @override
  Widget build(BuildContext context) => const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.workspace_premium_outlined, size: 14, color: kPremium),
          SizedBox(width: 3),
          Text('프리미엄',
              style: TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w700, color: kPremium)),
        ],
      );
}

/// A preset chip. [locked] (premium style, not entitled) gets a gold outline
/// and crown; an entitled premium style keeps a small plain crown so the group
/// still reads as "the premium ones"; [premium] false is a normal chip.
class PremiumChip extends StatelessWidget {
  const PremiumChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onSelected,
    this.premium = false,
    this.locked = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onSelected;
  final bool premium;
  final bool locked;

  @override
  Widget build(BuildContext context) {
    final crown = premium
        ? Padding(
            padding: const EdgeInsets.only(right: 4),
            child: Icon(Icons.workspace_premium_outlined,
                size: locked ? 16 : 14, color: kPremium, semanticLabel: '프리미엄'),
          )
        : null;
    return ChoiceChip(
      // The selected chip says so by a check, not by colour alone. The check sits in a slot every chip
      // keeps (the built-in checkmark would widen only the selected one and reflow the Wrap).
      showCheckmark: false,
      avatar: SizedBox(
        key: const Key('chipCheckSlot'),
        width: 16,
        height: 16,
        child: selected
            ? Icon(Icons.check_rounded,
                size: 16, color: Theme.of(context).colorScheme.onSurface)
            : null,
      ),
      avatarBoxConstraints:
          const BoxConstraints.tightFor(width: 16, height: 16),
      visualDensity: VisualDensity.compact,
      // The label sits 4 dp from the check slot (the check must not touch it). Both
      // sides of the label are 22 dp (left: 2 + 16 slot + 4; right: 16 mirror + 6), so it
      // stays centred and the chip is as wide as before the gap.
      padding: const EdgeInsets.only(left: 2, right: 6),
      labelPadding: const EdgeInsets.only(left: 4),
      backgroundColor: premium ? kPremiumTint : null,
      side: locked
          ? const BorderSide(color: kPremium, width: 1.2)
          : premium
              ? BorderSide(color: kPremium.withValues(alpha: 0.45))
              : null,
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (crown != null) crown,
          Text(label, style: premium ? const TextStyle(color: kPremium) : null),
          // Mirrors the avatar slot on the left so the label sits in the middle.
          const SizedBox(width: 16),
        ],
      ),
      selected: selected,
      onSelected: (_) => onSelected(),
    );
  }
}

/// A premium slider the user does not own yet: the real track at 40% so it
/// reads as "there, but not yours", a gold pill in place of the value, and a
/// tap anywhere opens the Premium sheet.
class LockedSlider extends StatelessWidget {
  const LockedSlider({
    super.key,
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onTap,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    return Semantics(
      button: true,
      label: label,
      value: '프리미엄 기능',
      onTap: onTap,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: ConstrainedBox(
          // Grows with the text scale instead of clipping the label.
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(
            children: [
              SizedBox(
                width: scaledWidth(context, 88),
                child: Text(label,
                    style: tt.bodyMedium,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis),
              ),
              Expanded(
                // Muted but visible: the theme's disabled colours are nearly
                // invisible on the stage.
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    disabledActiveTrackColor: kLockedFill,
                    disabledInactiveTrackColor: kTrackOff,
                    disabledThumbColor: const Color(0xFFB7A8D6),
                  ),
                  child: SizedBox(
                    height: 48,
                    child: Slider(
                      value: value,
                      min: min,
                      max: max,
                      padding: const EdgeInsets.symmetric(horizontal: 9),
                      onChanged: null,
                    ),
                  ),
                ),
              ),
              // Grows as far as the label column does (scaledWidth), so the
              // row still fits a narrow window at the largest text sizes.
              MediaQuery.withClampedTextScaling(
                  maxScaleFactor: 1.5, child: const PremiumPill()),
            ],
          ),
        ),
      ),
    );
  }
}

import 'package:flutter/material.dart';

import 'ui_colors.dart';

/// Rounded dark card used by the 1.0.9 screens (the mockups' "panel").
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.margin,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        padding: padding,
        decoration: BoxDecoration(
          color: kPanel,
          borderRadius: BorderRadius.circular(kRadiusPanel),
          border: Border.all(color: kPanelBorder),
        ),
        child: child,
      );
}

/// A [FilledButton] (so finders and a11y roles still match) painted with a
/// gradient. Pass [child] to override the label/icon row (e.g. a spinner).
class GradientButton extends StatelessWidget {
  const GradientButton({
    super.key,
    this.label,
    this.icon,
    this.child,
    this.onPressed,
    this.colors = kNeonGradient,
    this.foreground = Colors.white,
  }) : assert(label != null || child != null);

  final String? label;
  final IconData? icon;
  final Widget? child;
  final VoidCallback? onPressed;
  final List<Color> colors;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final content = child ??
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 20),
              const SizedBox(width: 8)
            ],
            Flexible(child: Text(label!, textAlign: TextAlign.center)),
          ],
        );
    final radius = BorderRadius.circular(kRadiusButton);
    // The gradient is a DecoratedBox inside the Opacity (an Ink paints on the
    // ancestor Material: it ignored the fade, and did not scroll with a sheet).
    // The transparent Material keeps the splash above the gradient.
    return Opacity(
      opacity: onPressed == null ? 0.4 : 1,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: colors),
          borderRadius: radius,
        ),
        child: Material(
          type: MaterialType.transparency,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.transparent,
              disabledBackgroundColor: Colors.transparent,
              foregroundColor: foreground,
              disabledForegroundColor: foreground,
              shadowColor: Colors.transparent,
              shape: RoundedRectangleBorder(borderRadius: radius),
              textStyle: const TextStyle(fontWeight: FontWeight.w700),
            ),
            onPressed: onPressed,
            child: content,
          ),
        ),
      ),
    );
  }
}

/// A fixed column width ([base] dp at normal text size) that grows with the
/// text scale, up to 1.5x, so labels in slider rows wrap instead of clipping.
double scaledWidth(BuildContext context, double base) =>
    MediaQuery.textScalerOf(context).scale(base).clamp(base, base * 1.5);

/// Logo mark plus the app name, left-aligned in the app bar.
class AppLogo extends StatelessWidget {
  const AppLogo({super.key});

  static const _name = '에코마이크';
  static const double _mark = 26;
  static const double _gap = 8;

  @override
  Widget build(BuildContext context) {
    final mark = ExcludeSemantics(
      child: ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (r) =>
            const LinearGradient(colors: kNeonGradient).createShader(r),
        child: const Icon(Icons.graphic_eq_rounded, size: _mark),
      ),
    );
    final style = Theme.of(context)
        .textTheme
        .titleLarge
        ?.copyWith(fontWeight: FontWeight.w700);
    // Two glyphs of the name (a Hangul syllable is as wide as the font size).
    final least =
        2 * MediaQuery.textScalerOf(context).scale(style?.fontSize ?? 22);
    return LayoutBuilder(
      builder: (context, box) {
        // The app bar gives the title what its actions leave. At large text
        // sizes in a narrow window that is less than the mark and the gap
        // (fixed widths: no flexible name can make room for them), or leaves
        // the name a box that shows an ellipsis and little else. The name is
        // then left out, still read out, and the mark shrinks to fit.
        if (box.maxWidth < _mark + _gap + least) {
          return Semantics(
            label: _name,
            child: FittedBox(fit: BoxFit.scaleDown, child: mark),
          );
        }
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            mark,
            const SizedBox(width: _gap),
            // Shrinks (then ellipsizes) beside the app bar actions at large text sizes.
            Flexible(
              child: Text(_name,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
            ),
          ],
        );
      },
    );
  }
}

/// 40 dp round close button for bottom sheets.
class SheetCloseButton extends StatelessWidget {
  const SheetCloseButton({super.key});

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: '닫기',
        icon: const Icon(Icons.close_rounded),
        style: IconButton.styleFrom(
          backgroundColor:
              Theme.of(context).colorScheme.surfaceContainerHighest,
          fixedSize: const Size(40, 40),
        ),
        onPressed: () => Navigator.of(context).maybePop(),
      );
}

/// A raster slot under `assets/images/mockup_109/`. While the file is missing
/// (or fails to decode) [fallback] is drawn at the same size.
class MockupImage extends StatelessWidget {
  const MockupImage({
    super.key,
    required this.name,
    required this.width,
    required this.height,
    required this.fallback,
    this.fit = BoxFit.contain,
    this.alignment = Alignment.center,
  });

  final String name;
  final double width;
  final double height;
  final Widget fallback;
  final BoxFit fit;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) => Image.asset(
        'assets/images/mockup_109/$name',
        width: width,
        height: height,
        fit: fit,
        alignment: alignment,
        excludeFromSemantics: true,
        errorBuilder: (_, __, ___) =>
            SizedBox(width: width, height: height, child: fallback),
      );
}

/// Stand-in for `hero_mic.webp`: a violet/pink glow with a faint mic.
Widget heroFallback() => const DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(0.4, -0.2),
          radius: 0.9,
          colors: [
            Color(0x59FF4FA3), // kNeonB @35%
            Color(0x409B5CFF), // kNeonA @25%
            Color(0x00000000),
          ],
        ),
      ),
      child: Center(
        child: ExcludeSemantics(
          child: Icon(Icons.mic_rounded, size: 96, color: Color(0x2EFFFFFF)),
        ),
      ),
    );

/// Stand-in for `premium_crown.webp`: a gold disc with a crown.
Widget crownFallback(double size) => ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          gradient: LinearGradient(colors: kPremiumGradient),
        ),
        child: Icon(Icons.workspace_premium_rounded,
            size: size * 0.55, color: kPremiumOn),
      ),
    );

/// The slider track with a hairline around it: the dark inactive track is
/// 3:1 against the neon fill, the outline ([kTrackEdge]) is 3:1 against the page.
class OutlinedSliderTrackShape extends RoundedRectSliderTrackShape {
  const OutlinedSliderTrackShape();

  @override
  void paint(
    PaintingContext context,
    Offset offset, {
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required Animation<double> enableAnimation,
    required Offset thumbCenter,
    Offset? secondaryOffset,
    bool isEnabled = false,
    bool isDiscrete = false,
    required TextDirection textDirection,
    double additionalActiveTrackHeight = 2,
  }) {
    super.paint(context, offset,
        parentBox: parentBox,
        sliderTheme: sliderTheme,
        enableAnimation: enableAnimation,
        thumbCenter: thumbCenter,
        secondaryOffset: secondaryOffset,
        isEnabled: isEnabled,
        isDiscrete: isDiscrete,
        textDirection: textDirection,
        additionalActiveTrackHeight: additionalActiveTrackHeight);
    final rect = getPreferredRect(
        parentBox: parentBox,
        offset: offset,
        sliderTheme: sliderTheme,
        isEnabled: isEnabled,
        isDiscrete: isDiscrete);
    // Only the inactive part: the active fill is taller than the track rect
    // (6 dp against 4 dp), so an outline over it would show as a stripe inside the fill.
    final canvas = context.canvas;
    final x = thumbCenter.dx;
    canvas
      ..save()
      ..clipRect(textDirection == TextDirection.ltr
          ? Rect.fromLTRB(x, rect.top - 1, rect.right + 1, rect.bottom + 1)
          : Rect.fromLTRB(rect.left - 1, rect.top - 1, x, rect.bottom + 1))
      ..drawRRect(
          RRect.fromRectAndRadius(rect, Radius.circular(rect.height / 2)),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1
            ..color = kTrackEdge)
      ..restore();
  }
}

/// A [LinearProgressIndicator]-style bar needs its outline too: [child] inside a
/// hairline [kTrackEdge] border.
class OutlinedTrack extends StatelessWidget {
  const OutlinedTrack({super.key, required this.child, this.radius = 5});

  final Widget child;
  final double radius;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(radius),
          border: Border.all(color: kTrackEdge),
        ),
        child: Padding(padding: const EdgeInsets.all(1), child: child),
      );
}

/// [text] with U+2060 (word joiner) between the letters of each word so a line
/// breaks only at spaces: Korean text otherwise wraps between any two syllables
/// ("녹/음을").
String keepWords(String text) => text.splitMapJoin(
      RegExp(r'[^\s\u2060]+'),
      onMatch: (m) => m[0]!.characters.join('\u2060'),
    );

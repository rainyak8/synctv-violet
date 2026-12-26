import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:synctv_app/theme/app_colors.dart';

/// The split V is paired with a text label. Keep the paths in web/index.html
/// identical so the loading screen can paint it before Flutter starts.
class VioletMark extends StatelessWidget {
  const VioletMark({super.key, required this.width, this.color});

  final double width;
  final Color? color;

  static const _svg = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 40 36">
  <path d="M0 0H11L24 36H13Z M29 0H40L26 36L20.5 20.75Z"/>
</svg>''';

  @override
  Widget build(BuildContext context) => SvgPicture.string(
    _svg,
    width: width,
    height: width * 0.9,
    excludeFromSemantics: true,
    colorFilter: ColorFilter.mode(
      color ?? AppColors.brand(Theme.of(context).brightness),
      BlendMode.srcIn,
    ),
  );
}

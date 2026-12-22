// 單行文字：放不下時整行縮小，不換行、不截斷（英文字數比中文多，按鈕 / 欄位用）
import 'package:flutter/material.dart';

class FitText extends StatelessWidget {
  final String text;
  final TextStyle? style;
  final Alignment alignment;
  const FitText(this.text, {super.key, this.style, this.alignment = Alignment.center});

  @override
  Widget build(BuildContext context) => FittedBox(fit: BoxFit.scaleDown, alignment: alignment,
      child: Text(text, maxLines: 1, softWrap: false, style: style));
}

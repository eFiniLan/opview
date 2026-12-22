// 介面語言選擇（dp1.0）：自動（跟隨系統）/ 繁體中文 / English。主畫面右上角與顯示設定共用。
import 'package:flutter/material.dart';
import 'package:opview/common/i18n.dart';

/// 選項名稱；語言本身用該語言寫，看不懂目前介面也找得到自己的語言
String langModeLabel(LangMode m) => switch (m) {
  LangMode.auto => tr('自動（跟隨系統）', 'Auto (system language)'),
  LangMode.zh => '繁體中文',
  LangMode.en => 'English',
};

Future<void> showLanguagePicker(BuildContext context) async {
  final now = AppLang.instance.mode;
  final v = await showDialog<LangMode>(context: context, builder: (ctx) => SimpleDialog(
    title: const Row(children: [Icon(Icons.language), SizedBox(width: 8), Expanded(child: Text('語言 / Language'))]),
    children: [
      for (final m in LangMode.values)
        ListTile(
          key: ValueKey('lang-${m.name}'),
          leading: Icon(m == now ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              color: m == now ? Theme.of(ctx).colorScheme.primary : null),
          title: Text(langModeLabel(m)),
          onTap: () => Navigator.pop(ctx, m),
        ),
    ],
  ));
  if (v != null && v != now) await AppLang.instance.setMode(v);
}

/// 主畫面右上角的語言按鈕（圓形，和「版面設定」膠囊同款外框）
class LanguageButton extends StatelessWidget {
  final Color fill, border, iconColor;
  const LanguageButton({super.key, required this.fill, required this.border, required this.iconColor});

  @override
  Widget build(BuildContext context) => Tooltip(message: '語言 / Language', child: Material(
    color: fill,
    shape: CircleBorder(side: BorderSide(color: border, width: 1.2)),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: () => showLanguagePicker(context),
      child: SizedBox(width: 34, height: 34, child: Icon(Icons.language, size: 19, color: iconColor)),
    ),
  ));
}

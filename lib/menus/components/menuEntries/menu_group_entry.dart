import 'package:finamp/menus/components/menuEntries/menu_entry.dart';
import 'package:flutter/material.dart';

/// Opens and closes a group of less used entries in a menu, which follow it while it's [open].
class MenuGroupEntry extends StatelessWidget implements HideableMenuEntry {
  const MenuGroupEntry({
    super.key,
    required this.title,
    required this.icon,
    required this.open,
    required this.onToggle,
  });

  final String title;
  final IconData icon;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => Semantics(
    expanded: open,
    child: Material(
      color: Colors.transparent,
      child: ListTile(
        leading: Icon(icon, color: ColorScheme.of(context).primary),
        title: Text(title),
        trailing: Icon(open ? Icons.expand_less : Icons.expand_more),
        onTap: onToggle,
      ),
    ),
  );

  @override
  bool get isVisible => true;
}

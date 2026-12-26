import 'package:flutter/material.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';

class PlaylistSearchField extends StatelessWidget {
  const PlaylistSearchField({
    super.key,
    required this.controller,
    required this.label,
    required this.onSearch,
  });

  final TextEditingController controller;
  final String label;
  final VoidCallback onSearch;

  @override
  Widget build(BuildContext context) {
    return AppTextField(
      controller: controller,
      label: label,
      showLabel: false,
      hintText: label,
      filled: true,
      borderRadius: BorderRadius.circular(8),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      enabledBorderSide: BorderSide.none,
      focusedBorderSide: BorderSide(
        color: Theme.of(context).colorScheme.onSurface,
      ),
      prefixIcon: Icons.search_rounded,
      showClearButton: true,
      onChanged: (value) {
        if (value.isEmpty) onSearch();
      },
      onSubmitted: (_) => onSearch(),
    );
  }
}

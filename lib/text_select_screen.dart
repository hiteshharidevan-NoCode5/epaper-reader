import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class TextSelectScreen extends StatefulWidget {
  final int pageNumber;
  final String pageText;

  const TextSelectScreen({
    super.key,
    required this.pageNumber,
    required this.pageText,
  });

  @override
  State<TextSelectScreen> createState() => _TextSelectScreenState();
}

class _TextSelectScreenState extends State<TextSelectScreen> {
  String _selectedSnippet = '';

  Future<void> _copyText(String text, String label) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: clean));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Copied $label to clipboard'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          'Select Text — Page ${widget.pageNumber}',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
        ),
        actions: [
          if (_selectedSnippet.isNotEmpty)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: Colors.teal,
                visualDensity: VisualDensity.compact,
              ),
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('Copy Selection'),
              onPressed: () => _copyText(_selectedSnippet, 'selected text'),
            ),
          IconButton(
            tooltip: 'Copy Entire Page',
            icon: const Icon(Icons.copy_all_rounded),
            onPressed: () => _copyText(widget.pageText, 'full page text'),
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: const Color(0xFF1A2625),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: const Text(
              'Long-press any word and drag handles to select, then tap Copy (or use Android menu for OpenLex).',
              style: TextStyle(fontSize: 12, color: Colors.tealAccent),
            ),
          ),
          Expanded(
            child: SelectionArea(
              onSelectionChanged: (content) {
                setState(() {
                  _selectedSnippet = content?.plainText ?? '';
                });
              },
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(18),
                child: Text(
                  widget.pageText,
                  style: const TextStyle(
                    fontSize: 16,
                    height: 1.6,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

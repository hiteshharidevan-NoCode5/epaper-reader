import 'dart:io';
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:pdfx/pdfx.dart' as pdfx;
import 'package:syncfusion_flutter_pdf/pdf.dart' as sf;
import 'package:file_picker/file_picker.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const LightweightEPaperApp());
}

class LightweightEPaperApp extends StatelessWidget {
  const LightweightEPaperApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'NuzEPpr',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF141414),
        appBarTheme: const AppBarTheme(
          backgroundColor: Color(0xFF1E1E1E),
          elevation: 0,
        ),
      ),
      home: const ReaderHomeScreen(),
    );
  }
}

class ReaderHomeScreen extends StatefulWidget {
  const ReaderHomeScreen({super.key});

  @override
  State<ReaderHomeScreen> createState() => _ReaderHomeScreenState();
}

class _ReaderHomeScreenState extends State<ReaderHomeScreen> {
  static const _intentChannel = MethodChannel('epaper_reader/intent');

  pdfx.PdfController? _pdfController;
  Uint8List? _pdfBytes;
  final GlobalKey _viewerBoxKey = GlobalKey();

  String _documentTitle = 'NuzEPpr';
  int _pageCount = 0;
  int _currentPage = 1;
  bool _isLoading = false;
  int _viewerKey = 0;

  // --- 1. FIND ---
  bool _showFindBar = false;
  final TextEditingController _findCtrl = TextEditingController();
  List _findMatches = [];
  int _activeMatchIdx = -1;
  bool _isSearching = false;

  // --- 2. SELECT & COPY ---
  bool _isSelectMode = false;
  Offset? _dragStart;
  Offset? _dragCurrent;
  Rect? _frozenSelection;

  // --- 3. CPU / RAM / FPS ---
  bool _showCpuHud = false;
  Timer? _cpuTimer;
  double _rssMb = 0;
  double _fps = 60.0;
  int _frameCounter = 0;
  DateTime _lastFpsTick = DateTime.now();

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onHardwareKey);
    _setupNativeIntentListener();
  }

  @override
  void dispose() {
    _cpuTimer?.cancel();
    _findCtrl.dispose();
    HardwareKeyboard.instance.removeHandler(_onHardwareKey);
    _pdfController?.dispose();
    super.dispose();
  }

  void _toggleCpuHud() {
    setState(() => _showCpuHud = !_showCpuHud);
    if (_showCpuHud) {
      _lastFpsTick = DateTime.now();
      _frameCounter = 0;
      SchedulerBinding.instance.addPostFrameCallback(_countFrame);
      _updateStats();
      _cpuTimer = Timer.periodic(const Duration(seconds: 1), (_) => _updateStats());
    } else {
      _cpuTimer?.cancel();
    }
  }

  void _countFrame(Duration _) {
    if (!_showCpuHud || !mounted) return;
    _frameCounter++;
    SchedulerBinding.instance.addPostFrameCallback(_countFrame);
  }

  void _updateStats() {
    if (!mounted) return;
    final now = DateTime.now();
    final elapsed = now.difference(_lastFpsTick).inMilliseconds;
    final measuredFps = elapsed > 0 ? (_frameCounter * 1000.0 / elapsed) : 60.0;
    _frameCounter = 0;
    _lastFpsTick = now;
    setState(() {
      _rssMb = ProcessInfo.currentRss / (1024 * 1024);
      _fps = measuredFps.clamp(1.0, 120.0);
    });
  }

  Future<void> _setupNativeIntentListener() async {
    _intentChannel.setMethodCallHandler((call) async {
      if (call.method == 'onNewPdf' && call.arguments is Map) {
        final map = Map<String, dynamic>.from(call.arguments as Map);
        final bytes = map['bytes'] as Uint8List?;
        final title = map['title'] as String? ?? 'NuzEPpr';
        if (bytes != null) await _loadPdfData(bytes, title);
      }
    });
    try {
      final result = await _intentChannel.invokeMethod('getInitialPdf');
      if (result is Map) {
        final map = Map<String, dynamic>.from(result);
        final bytes = map['bytes'] as Uint8List?;
        final title = map['title'] as String? ?? 'NuzEPpr';
        if (bytes != null) await _loadPdfData(bytes, title);
      }
    } catch (_) {}
  }

  bool _onHardwareKey(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final key = event.logicalKey;
    final isCtrl = HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed;

    if (isCtrl && key == LogicalKeyboardKey.keyF && _pdfController != null) {
      setState(() => _showFindBar = !_showFindBar);
      return true;
    }
    if (isCtrl && key == LogicalKeyboardKey.keyC && _pdfController != null) {
      if (_frozenSelection != null) {
        _copySelectedText(_frozenSelection!);
      } else {
        _openSelectableTextSheet();
      }
      return true;
    }
    if (_showFindBar) return false;

    if (key == LogicalKeyboardKey.keyS && _pdfController != null) {
      _saveRenderedClipping(null);
      return true;
    }
    if (key == LogicalKeyboardKey.digit0 || key == LogicalKeyboardKey.numpad0) {
      _resetPageFit();
      return true;
    }
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.pageDown ||
        key == LogicalKeyboardKey.bracketRight) {
      _nextPage();
      return true;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.pageUp ||
        key == LogicalKeyboardKey.bracketLeft) {
      _prevPage();
      return true;
    }
    if (key == LogicalKeyboardKey.keyO) {
      _pickLocalFile();
      return true;
    }
    if (key == LogicalKeyboardKey.escape) {
      if (_isSelectMode) {
        _clearSelection();
        return true;
      }
      if (_pdfController != null) {
        _closeDocument();
        return true;
      }
    }
    return false;
  }

  void _clearSelection() {
    setState(() {
      _isSelectMode = false;
      _dragStart = null;
      _dragCurrent = null;
      _frozenSelection = null;
    });
  }

  // --- INTERACTIVE TEXT SELECTION SHEET ---
  Future<void> _openSelectableTextSheet() async {
    if (_pdfBytes == null) return;
    try {
      final doc = sf.PdfDocument(inputBytes: _pdfBytes!);
      final extractor = sf.PdfTextExtractor(doc);
      final text = extractor.extractText(
        startPageIndex: _currentPage - 1,
        endPageIndex: _currentPage - 1,
        layoutText: true,
      ).trim();
      doc.dispose();

      if (text.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No embedded text on this page (image-only scan).')),
        );
        return;
      }
      if (!mounted) return;
      showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: const Color(0xFF1E1E1E),
        builder: (ctx) => DraggableScrollableSheet(
          initialChildSize: 0.65,
          minChildSize: 0.4,
          maxChildSize: 0.92,
          expand: false,
          builder: (_, scrollCtrl) => Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      'Select Text — Page $_currentPage',
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                    const Spacer(),
                    FilledButton.icon(
                      icon: const Icon(Icons.copy_all_rounded, size: 16),
                      label: const Text('Copy All'),
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: text));
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Copied full page text to clipboard')),
                          );
                        }
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const Text(
                  'Long-press any word below to drag selection handles and copy.',
                  style: TextStyle(fontSize: 12, color: Colors.white60),
                ),
                const Divider(),
                Expanded(
                  child: SingleChildScrollView(
                    controller: scrollCtrl,
                    child: SelectableText(
                      text,
                      style: const TextStyle(fontSize: 15, height: 1.5, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Text extraction failed: $e')),
      );
    }
  }

  // --- COPY SELECTED BOX TEXT TO CLIPBOARD ---
  Future<void> _copySelectedText(Rect selRect) async {
    if (_pdfBytes == null) return;
    final box = _viewerBoxKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final viewSize = box.size;

    try {
      final doc = sf.PdfDocument(inputBytes: _pdfBytes!);
      final page = doc.pages[_currentPage - 1];
      final pdfW = page.size.width;
      final pdfH = page.size.height;

      // Map screen viewport coordinates -> PDF page coordinates (BoxFit.contain)
      final scale = (viewSize.width / pdfW) < (viewSize.height / pdfH)
          ? (viewSize.width / pdfW)
          : (viewSize.height / pdfH);
      final renderedW = pdfW * scale;
      final renderedH = pdfH * scale;
      final offsetX = (viewSize.width - renderedW) / 2.0;
      final offsetY = (viewSize.height - renderedH) / 2.0;

      final pdfSelRect = Rect.fromLTRB(
        ((selRect.left - offsetX) / scale).clamp(0.0, pdfW),
        ((selRect.top - offsetY) / scale).clamp(0.0, pdfH),
        ((selRect.right - offsetX) / scale).clamp(0.0, pdfW),
        ((selRect.bottom - offsetY) / scale).clamp(0.0, pdfH),
      );

      final extractor = sf.PdfTextExtractor(doc);
      final lines = extractor.extractTextLines(
        startPageIndex: _currentPage - 1,
        endPageIndex: _currentPage - 1,
      );

      final expandedRect = pdfSelRect.inflate(8.0);
      final buffer = StringBuffer();
      for (final line in lines) {
        final words = line.wordCollection;
        if (words.isEmpty) {
          if (line.bounds.overlaps(expandedRect)) buffer.writeln(line.text);
        } else {
          final matchedWords = <String>[];
          for (final w in words) {
            if (w.bounds.overlaps(expandedRect)) {
              matchedWords.add(w.text);
            }
          }
          if (matchedWords.isNotEmpty) {
            buffer.writeln(matchedWords.join(' '));
          }
        }
      }
      doc.dispose();

      final extracted = buffer.toString().trim();
      if (extracted.isEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No selectable text inside box — tap Save Image instead.')),
        );
        return;
      }

      await Clipboard.setData(ClipboardData(text: extracted));
      if (!mounted) return;
      _clearSelection();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Copied selected text (${extracted.length} chars) to clipboard')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Select copy failed: $e')),
      );
    }
  }

  // --- RENDER & SAVE CROPPED IMAGE DIRECTLY FROM PDF (BYPASSES SCOPED STORAGE BLOCK) ---
  Future<void> _saveRenderedClipping(Rect? selRect) async {
    if (_pdfBytes == null) return;
    final box = _viewerBoxKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return;
    final viewSize = box.size;

    try {
      final pdfDoc = await pdfx.PdfDocument.openData(_pdfBytes!);
      final page = await pdfDoc.getPage(_currentPage);
      final renderW = page.width * 2.0;
      final renderH = page.height * 2.0;
      final pageImg = await page.render(
        width: renderW,
        height: renderH,
        format: pdfx.PdfPageImageFormat.png,
        backgroundColor: '#FFFFFF',
      );
      await page.close();
      await pdfDoc.close();

      if (pageImg == null) return;
      Uint8List outBytes = pageImg.bytes;

      if (selRect != null && selRect.width > 12 && selRect.height > 12) {
        final scale = (viewSize.width / renderW) < (viewSize.height / renderH)
            ? (viewSize.width / renderW)
            : (viewSize.height / renderH);
        final renderedW = renderW * scale;
        final renderedH = renderH * scale;
        final offsetX = (viewSize.width - renderedW) / 2.0;
        final offsetY = (viewSize.height - renderedH) / 2.0;

        final cropSrc = Rect.fromLTRB(
          ((selRect.left - offsetX) / scale).clamp(0.0, renderW),
          ((selRect.top - offsetY) / scale).clamp(0.0, renderH),
          ((selRect.right - offsetX) / scale).clamp(0.0, renderW),
          ((selRect.bottom - offsetY) / scale).clamp(0.0, renderH),
        );

        if (cropSrc.width > 10 && cropSrc.height > 10) {
          final codec = await ui.instantiateImageCodec(pageImg.bytes);
          final frame = await codec.getNextFrame();
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          final dst = Rect.fromLTWH(0, 0, cropSrc.width, cropSrc.height);
          canvas.drawImageRect(frame.image, cropSrc, dst, Paint());
          final croppedImg = await recorder.endRecording().toImage(
            cropSrc.width.round(),
            cropSrc.height.round(),
          );
          final bd = await croppedImg.toByteData(format: ui.ImageByteFormat.png);
          if (bd != null) outBytes = bd.buffer.asUint8List();
        }
      }

      final prefix = selRect != null ? 'Clip' : 'ePaper';
      final fileName = '${prefix}_p${_currentPage}_${DateTime.now().millisecondsSinceEpoch}.png';

      // Save via Android MediaStore / FilePicker saveFile so Android 11-16 never blocks it
      final savedPath = await FilePicker.platform.saveFile(
        dialogTitle: 'Save Newspaper Clipping',
        fileName: fileName,
        type: FileType.image,
        bytes: outBytes,
      );

      if (!mounted) return;
      _clearSelection();
      if (savedPath != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Saved: $fileName')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save image failed: $e')),
      );
    }
  }

  Future<void> _runFind(String query) async {
    final q = query.trim().toLowerCase();
    if (q.isEmpty || _pdfBytes == null) {
      setState(() {
        _findMatches = [];
        _activeMatchIdx = -1;
      });
      return;
    }
    setState(() => _isSearching = true);
    await Future.delayed(const Duration(milliseconds: 20));
    try {
      final doc = sf.PdfDocument(inputBytes: _pdfBytes!);
      final extractor = sf.PdfTextExtractor(doc);
      final results = [];
      for (int i = 0; i < doc.pages.count; i++) {
        final txt = extractor.extractText(startPageIndex: i, endPageIndex: i);
        final lower = txt.toLowerCase();
        int idx = lower.indexOf(q);
        if (idx != -1) {
          final start = (idx - 25).clamp(0, txt.length);
          final end = (idx + q.length + 35).clamp(0, txt.length);
          final snippet = txt.substring(start, end).replaceAll(RegExp(r'\s+'), ' ');
          results.add({'page': i + 1, 'snippet': '...$snippet...'});
        }
      }
      doc.dispose();
      if (!mounted) return;
      setState(() {
        _findMatches = results;
        _activeMatchIdx = results.isNotEmpty ? 0 : -1;
        _isSearching = false;
      });
      if (results.isNotEmpty) {
        _jumpToPage(results[0]['page'] as int);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _isSearching = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Search error: $e')),
      );
    }
  }

  void _stepMatch(int delta) {
    if (_findMatches.isEmpty) return;
    final nextIdx = (_activeMatchIdx + delta) % _findMatches.length;
    setState(() => _activeMatchIdx = nextIdx);
    _jumpToPage(_findMatches[nextIdx]['page'] as int);
  }

  void _jumpToPage(int targetPage) {
    if (_pdfController == null || _pdfBytes == null) return;
    _pdfController?.dispose();
    final fresh = pdfx.PdfController(
      document: pdfx.PdfDocument.openData(_pdfBytes!),
      initialPage: targetPage,
    );
    setState(() {
      _pdfController = fresh;
      _currentPage = targetPage;
      _viewerKey++;
    });
  }

  Future<void> _loadPdfData(Uint8List bytes, String title) async {
    setState(() => _isLoading = true);
    try {
      _pdfController?.dispose();
      final controller = pdfx.PdfController(
        document: pdfx.PdfDocument.openData(bytes),
        initialPage: 1,
      );
      final doc = await controller.document;
      if (!mounted) return;
      setState(() {
        _pdfBytes = bytes;
        _documentTitle = title;
        _pageCount = doc.pagesCount;
        _currentPage = 1;
        _pdfController = controller;
        _isLoading = false;
        _findMatches = [];
        _activeMatchIdx = -1;
        _clearSelection();
        _viewerKey++;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to load PDF: $e')),
      );
    }
  }

  Future<void> _pickLocalFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pdf'],
        withData: true,
      );
      if (result != null && result.files.single.bytes != null) {
        await _loadPdfData(result.files.single.bytes!, result.files.single.name);
      } else if (result != null && result.files.single.path != null) {
        final bytes = await File(result.files.single.path!).readAsBytes();
        await _loadPdfData(bytes, result.files.single.name);
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Error choosing file: $e')),
      );
    }
  }

  void _closeDocument() {
    _pdfController?.dispose();
    setState(() {
      _pdfController = null;
      _pdfBytes = null;
      _documentTitle = 'NuzEPpr';
      _pageCount = 0;
      _currentPage = 1;
      _showFindBar = false;
      _clearSelection();
    });
  }

  void _nextPage() {
    if (_pdfController != null && _currentPage < _pageCount) {
      _pdfController!.nextPage(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    }
  }

  void _prevPage() {
    if (_pdfController != null && _currentPage > 1) {
      _pdfController!.previousPage(
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    }
  }

  void _resetPageFit() => _jumpToPage(_currentPage);

  @override
  Widget build(BuildContext context) {
    final Rect? activeRect = _frozenSelection ??
        ((_dragStart != null && _dragCurrent != null)
            ? Rect.fromPoints(_dragStart!, _dragCurrent!)
            : null);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          _pdfController != null ? _documentTitle : 'NuzEPpr',
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (_pdfController != null) ...[
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Find Text (Ctrl+F)',
              icon: Icon(
                Icons.search_rounded,
                color: _showFindBar ? Colors.amberAccent : null,
              ),
              onPressed: () => setState(() => _showFindBar = !_showFindBar),
            ),
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Select Area (Copy Text / Clip Image)',
              icon: Icon(
                Icons.crop_rounded,
                color: _isSelectMode ? Colors.tealAccent : null,
              ),
              onPressed: () {
                if (_isSelectMode) {
                  _clearSelection();
                } else {
                  setState(() {
                    _isSelectMode = true;
                    _dragStart = null;
                    _dragCurrent = null;
                    _frozenSelection = null;
                  });
                }
              },
            ),
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Copy Page Text (Ctrl+C)',
              icon: const Icon(Icons.copy_all_rounded),
              onPressed: _openSelectableTextSheet,
            ),
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Fit Page to Screen (0)',
              icon: const Icon(Icons.fit_screen_rounded),
              onPressed: _resetPageFit,
            ),
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Previous Page (←)',
              icon: const Icon(Icons.chevron_left_rounded),
              onPressed: _currentPage > 1 ? _prevPage : null,
            ),
            Center(
              child: Text(
                '$_currentPage/$_pageCount',
                style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
              ),
            ),
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Next Page (→)',
              icon: const Icon(Icons.chevron_right_rounded),
              onPressed: _currentPage < _pageCount ? _nextPage : null,
            ),
            IconButton(
              focusNode: FocusNode(canRequestFocus: false),
              tooltip: 'Close (Esc)',
              icon: const Icon(Icons.close_rounded),
              onPressed: _closeDocument,
            ),
          ],
          IconButton(
            focusNode: FocusNode(canRequestFocus: false),
            tooltip: 'CPU & RAM Monitor',
            icon: Icon(
              Icons.memory_rounded,
              color: _showCpuHud ? Colors.lightGreenAccent : null,
            ),
            onPressed: _toggleCpuHud,
          ),
          IconButton(
            focusNode: FocusNode(canRequestFocus: false),
            tooltip: 'Open PDF (O)',
            icon: const Icon(Icons.folder_open_rounded),
            onPressed: _pickLocalFile,
          ),
        ],
      ),
      body: Column(
        children: [
          if (_showCpuHud)
            Container(
              width: double.infinity,
              color: const Color(0xFF102518),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: Row(
                children: [
                  const Icon(Icons.speed_rounded, size: 15, color: Colors.lightGreenAccent),
                  const SizedBox(width: 8),
                  Text(
                    'CPU/UI: ${_fps.toStringAsFixed(0)} FPS   |   RAM: ${_rssMb.toStringAsFixed(1)} MB   |   Cores: ${Platform.numberOfProcessors}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontFamily: 'monospace',
                      color: Colors.lightGreenAccent,
                    ),
                  ),
                ],
              ),
            ),
          if (_showFindBar && _pdfController != null)
            Container(
              color: const Color(0xFF242424),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _findCtrl,
                          autofocus: true,
                          style: const TextStyle(fontSize: 14),
                          decoration: const InputDecoration(
                            hintText: 'Find word or headline in ePaper...',
                            isDense: true,
                            border: OutlineInputBorder(),
                            contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          ),
                          onSubmitted: _runFind,
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton(
                        icon: const Icon(Icons.search_rounded),
                        onPressed: () => _runFind(_findCtrl.text),
                      ),
                      if (_findMatches.isNotEmpty) ...[
                        Text(
                          '${_activeMatchIdx + 1}/${_findMatches.length}',
                          style: const TextStyle(fontSize: 12),
                        ),
                        IconButton(
                          icon: const Icon(Icons.keyboard_arrow_up_rounded),
                          onPressed: () => _stepMatch(-1),
                        ),
                        IconButton(
                          icon: const Icon(Icons.keyboard_arrow_down_rounded),
                          onPressed: () => _stepMatch(1),
                        ),
                      ],
                      IconButton(
                        icon: const Icon(Icons.close_rounded, size: 18),
                        onPressed: () => setState(() => _showFindBar = false),
                      ),
                    ],
                  ),
                  if (_isSearching)
                    const Padding(
                      padding: EdgeInsets.only(top: 4),
                      child: LinearProgressIndicator(minHeight: 2),
                    ),
                  if (!_isSearching && _findMatches.isNotEmpty && _activeMatchIdx >= 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'Page ${_findMatches[_activeMatchIdx]['page']}: ${_findMatches[_activeMatchIdx]['snippet']}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, color: Colors.amberAccent),
                      ),
                    ),
                ],
              ),
            ),
          if (_isSelectMode && _pdfController != null)
            Container(
              width: double.infinity,
              color: const Color(0xFF0E2F2D),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _frozenSelection == null
                          ? 'Drag a box over any article to select it.'
                          : 'Selection ready:',
                      style: const TextStyle(fontSize: 12, color: Colors.tealAccent),
                    ),
                  ),
                  if (_frozenSelection != null) ...[
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.teal,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: const Icon(Icons.copy_rounded, size: 15),
                      label: const Text('Copy Text', style: TextStyle(fontSize: 12)),
                      onPressed: () => _copySelectedText(_frozenSelection!),
                    ),
                    const SizedBox(width: 6),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.blueGrey.shade700,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: const Icon(Icons.image_outlined, size: 15),
                      label: const Text('Save Image', style: TextStyle(fontSize: 12)),
                      onPressed: () => _saveRenderedClipping(_frozenSelection!),
                    ),
                  ],
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 18, color: Colors.tealAccent),
                    onPressed: _clearSelection,
                  ),
                ],
              ),
            ),
          Expanded(
            child: _isLoading
                ? const Center(child: CircularProgressIndicator())
                : _pdfController == null
                    ? Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(Icons.newspaper_rounded, size: 84, color: Colors.white24),
                            const SizedBox(height: 16),
                            const Text(
                              'NuzEPpr',
                              style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'Press O or click below to open any downloaded newspaper.',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 14, color: Colors.white54),
                            ),
                            const SizedBox(height: 20),
                            FilledButton.icon(
                              style: FilledButton.styleFrom(
                                backgroundColor: const Color(0xFF6B1D1D),
                              ),
                              icon: const Icon(Icons.folder_open_rounded),
                              label: const Text('Open ePaper from Files (O)'),
                              onPressed: _pickLocalFile,
                            ),
                          ],
                        ),
                      )
                    : Stack(
                        key: _viewerBoxKey,
                        children: [
                          pdfx.PdfView(
                            key: ValueKey('pdf_view_$_viewerKey'),
                            controller: _pdfController!,
                            scrollDirection: Axis.horizontal,
                            pageSnapping: true,
                            onDocumentLoaded: (doc) {
                              setState(() => _pageCount = doc.pagesCount);
                            },
                            onPageChanged: (page) {
                              setState(() {
                                _currentPage = page;
                                _frozenSelection = null;
                                _dragStart = null;
                                _dragCurrent = null;
                              });
                            },
                            builders: pdfx.PdfViewBuilders<pdfx.DefaultBuilderOptions>(
                              options: const pdfx.DefaultBuilderOptions(),
                              documentLoaderBuilder: (_) =>
                                  const Center(child: CircularProgressIndicator()),
                              pageLoaderBuilder: (_) =>
                                  const Center(child: CircularProgressIndicator()),
                              errorBuilder: (_, error) => Center(
                                child: Text('Error rendering page: $error'),
                              ),
                            ),
                          ),
                          if (_isSelectMode)
                            Positioned.fill(
                              child: GestureDetector(
                                onPanStart: (d) => setState(() {
                                  _frozenSelection = null;
                                  _dragStart = d.localPosition;
                                  _dragCurrent = d.localPosition;
                                }),
                                onPanUpdate: (d) => setState(() {
                                  _dragCurrent = d.localPosition;
                                }),
                                onPanEnd: (_) {
                                  if (_dragStart != null && _dragCurrent != null) {
                                    final r = Rect.fromPoints(_dragStart!, _dragCurrent!);
                                    if (r.width > 12 && r.height > 12) {
                                      setState(() => _frozenSelection = r);
                                    }
                                  }
                                },
                                child: Container(
                                  color: Colors.black26,
                                  child: activeRect == null
                                      ? null
                                      : Stack(
                                          children: [
                                            Positioned.fromRect(
                                              rect: activeRect,
                                              child: Container(
                                                decoration: BoxDecoration(
                                                  border: Border.all(
                                                    color: Colors.tealAccent,
                                                    width: 2,
                                                  ),
                                                  color: Colors.tealAccent.withOpacity(0.18),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                ),
                              ),
                            ),
                        ],
                      ),
          ),
        ],
      ),
    );
  }
}

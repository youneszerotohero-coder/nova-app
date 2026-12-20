import 'dart:io';
import 'dart:ui';

import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../desktop/desktop_layout.dart';

/// Where a downloaded file goes: a Lesson PDF (owner decision 2026-10-29,
/// stamped with the Student's name, phone and the date) or a chat PDF or
/// photo (D-233, the original file). Phones: the app's documents
/// (`downloads/`), then the system share sheet, from which the Student saves
/// it to Files, Photos or Drive, prints it or sends it. PC app: the Windows
/// share sheet cannot save a file, so the copy goes to the Downloads folder
/// and opens in the PC's reader.
abstract class FileSaver {
  /// Tests install a fake (no file system, no share sheet).
  static FileSaver Function() factory = () => isDesktopApp ? _DownloadsFolderSaver() : _ShareSheetSaver();

  /// [origin] anchors the share sheet on iPad. Returns the saved file's path
  /// when the copy stays in a folder the Student knows (PC app), else null.
  Future<String?> save(String fileName, List<int> bytes, {String mimeType = 'application/pdf', Rect? origin});
}

class _ShareSheetSaver implements FileSaver {
  @override
  Future<String?> save(String fileName, List<int> bytes, {String mimeType = 'application/pdf', Rect? origin}) async {
    final Directory documents = await getApplicationDocumentsDirectory();
    final Directory folder = await Directory('${documents.path}/downloads').create(recursive: true);
    final File file = await File('${folder.path}/$fileName').writeAsBytes(bytes, flush: true);
    await SharePlus.instance.share(ShareParams(
      files: <XFile>[XFile(file.path, mimeType: mimeType, name: fileName)],
      sharePositionOrigin: origin,
    ));
    return null;
  }
}

class _DownloadsFolderSaver implements FileSaver {
  @override
  Future<String?> save(String fileName, List<int> bytes, {String mimeType = 'application/pdf', Rect? origin}) async {
    final Directory folder = await getDownloadsDirectory() ?? await getApplicationDocumentsDirectory();
    final File file = await freeDownloadPath(folder.path, fileName).writeAsBytes(bytes, flush: true);
    await launchUrl(Uri.file(file.path));
    return file.path;
  }
}

/// `name.pdf`, then `name (2).pdf`, `name (3).pdf`…: an earlier copy is
/// never overwritten.
File freeDownloadPath(String folder, String fileName) {
  final int dot = fileName.lastIndexOf('.');
  final int split = dot > 0 ? dot : fileName.length;
  final String base = fileName.substring(0, split);
  final String extension = fileName.substring(split);
  File file = File('$folder${Platform.pathSeparator}$fileName');
  for (int n = 2; file.existsSync(); n++) {
    file = File('$folder${Platform.pathSeparator}$base ($n)$extension');
  }
  return file;
}

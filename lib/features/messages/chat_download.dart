import 'package:flutter/material.dart';

import '../../core/api/api_error_text.dart';
import '../../core/api/api_exception.dart';
import '../../core/desktop/desktop_layout.dart';
import '../../core/files/file_saver.dart';
import '../../core/i18n/nova_strings.dart';
import '../../core/widgets/nova_toast.dart';
import '../../data/chat_store.dart';

/// D-233: every viewer of a chat saves its PDFs and photos, the original
/// file, as Lesson PDFs are saved: the phone's share sheet (Files, Photos,
/// Drive…), or on the PC the Downloads folder, then the file opens. [bytes]
/// already loaded (the PDF viewer's) are not downloaded again; [button]
/// anchors the share sheet on iPad.
Future<void> saveChatFile(
  BuildContext context,
  ChatStore chat, {
  required int roomId,
  required int messageId,
  required bool image,
  List<int>? bytes,
  BuildContext? button,
}) async {
  final RenderBox? box = button?.findRenderObject() as RenderBox?;
  final Rect? origin = box == null || !box.hasSize ? null : box.localToGlobal(Offset.zero) & box.size;
  try {
    final ChatDownload copy = await chat.downloadCopy(roomId, messageId, image: image, bytes: bytes);
    final String? savedPath = await FileSaver.factory().save(copy.fileName, copy.bytes, mimeType: copy.mimeType, origin: origin);
    if (savedPath != null && context.mounted) {
      novaToast(context, context.trf('lesson.pdfSavedInDownloads', <String, String>{'name': copy.fileName}), icon: Icons.download_done_rounded);
    }
  } on ApiException catch (error) {
    if (context.mounted) novaToast(context, apiErrorText(context, error), icon: Icons.error_outline_rounded);
  } on Exception {
    if (context.mounted) {
      novaToast(context, context.tr(isDesktopApp ? 'chat.downloadFailedPc' : 'chat.downloadFailed'), icon: Icons.error_outline_rounded);
    }
  }
}

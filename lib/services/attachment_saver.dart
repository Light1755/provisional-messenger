import 'package:file_saver/file_saver.dart';
import 'package:flutter/foundation.dart';
import 'package:permission_handler/permission_handler.dart';

/// Saves a downloaded attachment somewhere the user can keep it.
///
/// This is intentionally outside the burn model: once the user saves a copy to
/// their device, the app can no longer delete it.
class AttachmentSaver {
  AttachmentSaver._();

  static Future<String> save({
    required String name,
    required String mime,
    required Uint8List bytes,
  }) async {
    final safeMime = mime.trim().isEmpty ? 'application/octet-stream' : mime;
    final safeName = _safeBaseName(name);
    final extension = _extensionOf(name, safeMime);
    final lowerMime = safeMime.toLowerCase();

    const isWeb = kIsWeb;
    final isAndroid = !isWeb && defaultTargetPlatform == TargetPlatform.android;
    final isIOS = !isWeb && defaultTargetPlatform == TargetPlatform.iOS;
    final isImage = lowerMime.startsWith('image/');
    final isVideo = lowerMime.startsWith('video/');

    // On Android, images go to Pictures/ and videos to Movies/; on iOS, use the
    // Photos library. Saving an image/video must not stop at app-private storage.
    if ((isAndroid || isIOS) && (isImage || isVideo)) {
      try {
        await FileSaver.instance.saveToGallery(
          name: safeName,
          bytes: bytes,
          fileExtension: extension,
          mimeType: MimeType.custom,
          customMimeType: safeMime,
        );
        return isImage ? 'Saved to your photos' : 'Saved to your videos';
      } catch (_) {
        // Fall back to shared Downloads on Android or app Documents on iOS.
      }
    }

    // file_saver.saveFile writes app-private storage on Android. Use shared
    // Downloads for every non-gallery file type: PDF, Office, ZIP, audio, etc.
    if (isAndroid) {
      try {
        await FileSaver.instance.saveToDownloads(
          name: safeName,
          bytes: bytes,
          fileExtension: extension,
          mimeType: MimeType.custom,
          customMimeType: safeMime,
        );
        return 'Saved to Downloads';
      } catch (_) {
        // Android 9 and below needs WRITE_EXTERNAL_STORAGE at runtime.
        final status = await Permission.storage.request();
        if (status.isGranted) {
          await FileSaver.instance.saveToDownloads(
            name: safeName,
            bytes: bytes,
            fileExtension: extension,
            mimeType: MimeType.custom,
            customMimeType: safeMime,
          );
          return 'Saved to Downloads';
        }
        rethrow;
      }
    }

    await FileSaver.instance.saveFile(
      name: safeName,
      bytes: bytes,
      fileExtension: extension,
      mimeType: MimeType.custom,
      customMimeType: safeMime,
    );

    if (isWeb) return 'Downloaded';
    if (isIOS) return 'Saved to this app’s Documents folder';
    return 'Saved';
  }

  static String _safeBaseName(String name) {
    var base = name.trim();
    final slash = base.lastIndexOf(RegExp(r'[/\\]'));
    if (slash >= 0) base = base.substring(slash + 1);
    final dot = base.lastIndexOf('.');
    if (dot > 0) base = base.substring(0, dot);
    if (base.isEmpty) base = 'attachment';
    base = base.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    if (base.length > 80) base = base.substring(0, 80);
    return base;
  }

  static String _extensionOf(String name, String mime) {
    final dot = name.lastIndexOf('.');
    if (dot > 0 && dot < name.length - 1 && name.length - dot <= 12) {
      return name.substring(dot + 1).toLowerCase();
    }
    switch (mime.toLowerCase()) {
      case 'image/jpeg':
        return 'jpg';
      case 'image/png':
        return 'png';
      case 'image/webp':
        return 'webp';
      case 'image/gif':
        return 'gif';
      case 'video/mp4':
        return 'mp4';
      case 'video/webm':
        return 'webm';
      case 'video/quicktime':
        return 'mov';
      case 'audio/mpeg':
        return 'mp3';
      case 'audio/mp4':
        return 'm4a';
      case 'audio/wav':
        return 'wav';
      case 'audio/webm':
        return 'webm';
      case 'application/pdf':
        return 'pdf';
      case 'application/zip':
        return 'zip';
      case 'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
        return 'docx';
      case 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet':
        return 'xlsx';
      case 'text/plain':
        return 'txt';
      default:
        return '';
    }
  }
}

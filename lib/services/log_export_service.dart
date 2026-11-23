import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

/// Gets diagnostic text off the device as a file instead of through the
/// clipboard.
///
/// The clipboard cannot carry a log. Android passes clip data across a Binder
/// transaction capped near 1 MB, and past that the copy fails with an
/// exception the operator never sees: the button reports success and nothing
/// pastes anywhere. iOS has no published cap but gives up at a similar scale.
/// The quotation backup logs pass that size within weeks, and they are the
/// only surviving record of a quotation that never reached the server — so
/// there has to be a route out that does not involve the clipboard at all.
///
/// A PDF handed to [Printing.sharePdf] is that route, and it reuses plumbing
/// this app already ships for invoices, quotations and credit notes: the
/// native share sheet, so the file leaves by mail, WhatsApp or AirDrop with no
/// size limit worth worrying about, and arrives as an attachment that can be
/// opened on a desktop.
///
/// PDF rather than a plain `.txt` because `Printing.sharePdf` hardcodes the
/// `application/pdf` MIME type on Android — handing it text bytes produces a
/// file the receiving app mislabels and may refuse to open.
class LogExportService {
  static final LogExportService _i = LogExportService._();
  factory LogExportService() => _i;
  LogExportService._();

  /// Renders [body] as a paginated monospaced document.
  ///
  /// The font is the PDF base-14 Courier, not a Google font: `PdfGoogleFonts`
  /// fetches over the network, and the device that most needs to export its
  /// logs is usually the one that cannot reach anything.
  Future<Uint8List> buildTextPdf({
    required String title,
    required String body,
  }) async {
    final doc = pw.Document();
    final mono = pw.Font.courier();
    final monoBold = pw.Font.courierBold();

    // One widget per line. MultiPage only breaks between widgets, so a single
    // Text holding the whole log would overflow the first page and silently
    // drop the rest — which is the exact failure this method exists to avoid.
    final lines = body.split('\n');

    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.fromLTRB(24, 24, 24, 24),
        header: (ctx) => pw.Padding(
          padding: const pw.EdgeInsets.only(bottom: 8),
          child: pw.Text(
            title,
            style: pw.TextStyle(font: monoBold, fontSize: 9),
          ),
        ),
        footer: (ctx) => pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.Text(
            'Page ${ctx.pageNumber} of ${ctx.pagesCount}',
            style: pw.TextStyle(font: mono, fontSize: 7),
          ),
        ),
        build: (ctx) => [
          for (final line in lines)
            pw.Text(
              // Courier is a Latin-1 font; anything outside it renders as a
              // blank and would quietly corrupt a SKU or a remark.
              line.replaceAll(RegExp(r'[^\x20-\x7E]'), '?'),
              style: pw.TextStyle(font: mono, fontSize: 7),
            ),
        ],
      ),
    );

    return doc.save();
  }

  /// Builds and hands the document to the native share sheet.
  Future<void> shareText({
    required String title,
    required String body,
    required String fileName,
  }) async {
    final bytes = await buildTextPdf(title: title, body: body);
    await Printing.sharePdf(bytes: bytes, filename: fileName);
  }
}

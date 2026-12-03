import 'package:material_ui/material_ui.dart';

import '../data/local_store.dart';
import '../expiry/expiry_parser.dart';

const _months = [
  'يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو', 'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر'
];

/// "12 مايو 2027": the month as a word, so day and month can never be confused on screen.
String formatDate(Ymd d, {DatePrecision precision = DatePrecision.day}) =>
    precision == DatePrecision.month ? '${_months[d.month - 1]} ${d.year}' : '${d.day} ${_months[d.month - 1]} ${d.year}';

String formatTime(DateTime t) {
  final l = t.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${l.year}/${two(l.month)}/${two(l.day)} ${two(l.hour)}:${two(l.minute)}';
}

class StatusLabel {
  const StatusLabel(this.text, this.color, this.icon);
  final String text;
  final Color color;
  final IconData icon;
}

StatusLabel statusOf(LocalReceipt r) {
  if (r.stage == UploadStage.failed) return const StatusLabel('فشل الإرسال', Colors.red, Icons.error_outline);
  if (r.stage != UploadStage.submitted) return const StatusLabel('بانتظار الإرسال', Colors.grey, Icons.cloud_upload_outlined);
  return switch (r.serverStatus) {
    'Posted' => const StatusLabel('مُرحّل للمخزون', Colors.green, Icons.check_circle_outline),
    'PendingReview' => const StatusLabel('بانتظار المشرف', Colors.orange, Icons.rate_review_outlined),
    'Rejected' => const StatusLabel('مرفوض', Colors.red, Icons.cancel_outlined),
    _ => const StatusLabel('قيد المعالجة', Colors.blue, Icons.hourglass_empty),
  };
}

const issueLabels = {
  'READING_MISMATCH': 'قراءة الهاتف تختلف عن قراءة الخادم',
  'NO_EXPIRY_DATE': 'لم يُقرأ تاريخ الانتهاء',
  'LOW_CONFIDENCE': 'القراءة غير مؤكدة',
  'AMBIGUOUS_DATE_ORDER': 'اليوم والشهر قد يكونان مقلوبين',
  'EXPIRED': 'المنتج منتهي الصلاحية',
  'BEYOND_SHELF_LIFE': 'التاريخ أبعد من العمر الافتراضي للصنف',
  'SHORT_SHELF_LIFE': 'الصلاحية المتبقية أقل من المسموح',
  'BATCH_MISMATCH': 'التاريخ يختلف عن بقية الشحنة',
  'INVENTORY_REJECTED': 'رفضه نظام المخزون',
  'INVENTORY_ERROR': 'خطأ من نظام المخزون',
  'PO_NOT_FOUND': 'أمر الشراء غير موجود',
  'LINE_NOT_FOUND': 'البند غير موجود في أمر الشراء',
  'DERIVED_FROM_MANUFACTURE': 'محسوب من تاريخ الإنتاج',
  'SERVER_CHECK_UNAVAILABLE': 'اعتُمدت قراءة الهاتف وحدها',
};

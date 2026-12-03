import 'package:material_ui/material_ui.dart';

import '../data/local_store.dart';
import '../expiry/expiry_parser.dart';

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

/// "12 May 2027": the month as a word, so day and month can never be confused on screen.
String formatDate(Ymd d, {DatePrecision precision = DatePrecision.day}) =>
    precision == DatePrecision.month ? '${_months[d.month - 1]} ${d.year}' : '${d.day} ${_months[d.month - 1]} ${d.year}';

String formatTime(DateTime t) {
  final l = t.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(l.day)} ${_months[l.month - 1]} ${two(l.hour)}:${two(l.minute)}';
}

String cartons(int n) => n == 1 ? '1 carton' : '$n cartons';

class StatusLabel {
  const StatusLabel(this.text, this.color, this.icon);
  final String text;
  final Color color;
  final IconData icon;
}

StatusLabel statusOf(LocalReceipt r) {
  if (r.stage == UploadStage.failed) return const StatusLabel('Failed', Colors.red, Icons.error_outline);
  if (r.stage != UploadStage.submitted) return const StatusLabel('Waiting to send', Colors.grey, Icons.cloud_upload_outlined);
  return switch (r.serverStatus) {
    'Posted' => const StatusLabel('Posted', Colors.green, Icons.check_circle_outline),
    'PendingReview' => const StatusLabel('In review', Colors.orange, Icons.rate_review_outlined),
    'Rejected' => const StatusLabel('Rejected', Colors.red, Icons.cancel_outlined),
    _ => const StatusLabel('Processing', Colors.blue, Icons.hourglass_empty),
  };
}

const issueLabels = {
  'READING_MISMATCH': "Phone and server read different dates",
  'NO_EXPIRY_DATE': 'No expiry date could be read',
  'LOW_CONFIDENCE': 'Reading is uncertain',
  'AMBIGUOUS_DATE_ORDER': 'Day and month may be swapped',
  'EXPIRED': 'Product is expired',
  'BEYOND_SHELF_LIFE': "Date is beyond the item's shelf life",
  'SHORT_SHELF_LIFE': 'Remaining shelf life is too short',
  'BATCH_MISMATCH': 'Date differs from the rest of the shipment',
  'INVENTORY_REJECTED': 'Rejected by the inventory system',
  'INVENTORY_ERROR': 'Inventory system error',
  'PO_NOT_FOUND': 'Purchase order not found',
  'LINE_NOT_FOUND': 'Line not found in the purchase order',
  'DERIVED_FROM_MANUFACTURE': 'Calculated from the manufacture date',
  'SERVER_CHECK_UNAVAILABLE': "Phone's reading used alone",
};

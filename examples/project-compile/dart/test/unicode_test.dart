import '../lib/label.dart';
import '../lib/review.dart';
import '../lib/size.dart';

void main() {
  assert(normalizeLabel('  个人 A ') == '个人 a');
  assert(!needsReview('🍊'));
  assert(labelSize('  🍊  ') == 2);
}

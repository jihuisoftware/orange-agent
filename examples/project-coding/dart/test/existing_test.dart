import '../lib/label.dart';
import '../lib/review.dart';

void main() {
  assert(!needsReview(' backup '));
  assert(normalizeLabel('existing') == 'existing');
}

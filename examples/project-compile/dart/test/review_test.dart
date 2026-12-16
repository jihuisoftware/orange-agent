import '../lib/review.dart';

void main() {
  assert(needsReview('   '));
  assert(needsReview('\t'));
  assert(!needsReview(' normal '));
}

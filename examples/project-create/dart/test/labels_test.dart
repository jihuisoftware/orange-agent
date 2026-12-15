import '../lib/labels.dart';

void main() {
  assert(normalize('   OrAnGe \t') == 'orange');
  assert(normalize('   ') == '');
}

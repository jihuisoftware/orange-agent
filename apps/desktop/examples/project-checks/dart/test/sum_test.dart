import 'package:sample/sum.dart';
void main() {
  if (sum(3,4)!=7 || sum(-7,1)!=-6 || sum(9,0)!=9) throw StateError('sum mismatch');
}

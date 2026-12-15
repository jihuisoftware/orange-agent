import 'package:sample/product.dart';
void main() {
  if (product(3,4)!=12 || product(-7,1)!=-7 || product(9,0)!=0) throw StateError('product mismatch');
}

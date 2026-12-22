/// Test catalog only. Do not infer processor-specific exponents for currencies
/// we have not reviewed, or turn integer microcredits into floating point.
const checkoutMinorDigits = <String, int>{
  'usd': 2,
  'eur': 2,
  'cny': 2,
  'hkd': 2,
  'jpy': 0,
  'sgd': 2,
};

String checkoutAmount(String currency, String minor) {
  if (!RegExp(r'^[a-z]{3}$').hasMatch(currency) ||
      !RegExp(r'^(0|[1-9][0-9]{0,18})$').hasMatch(minor) ||
      BigInt.parse(minor) > BigInt.parse('9223372036854775807')) {
    throw const FormatException('Invalid checkout amount');
  }
  final tag = currency.toUpperCase(), digits = checkoutMinorDigits[currency];
  if (digits == null) return '$tag $minor 最小货币单位';
  if (digits == 0) return '$tag $minor';
  final parts = minor.padLeft(digits + 1, '0');
  final end = parts.length - digits;
  return '$tag ${parts.substring(0, end)}.${parts.substring(end)}';
}

/// Convert a user-entered local amount without accepting exponents, signs,
/// currency-dependent rounding or fractional zero-decimal units.
String? checkoutMinorInput(String unit, String text) {
  final digits = checkoutMinorDigits[unit];
  if (digits == null ||
      !RegExp(r'^(0|[1-9][0-9]{0,7})(\.[0-9]{1,2})?$').hasMatch(text)) {
    return null;
  }
  final values = text.split('.');
  final fraction = values.length > 1 ? values.last : '';
  if (fraction.length > digits) return null;
  final amount = BigInt.parse(values.first + fraction.padRight(digits, '0'));
  if (amount == BigInt.zero || amount > BigInt.from(99999999)) return null;
  return amount.toString();
}

import 'dart:io';

/// Use the same deployment switch as the native HTTPS client. The server
/// refuses a mismatched ledger before any paired operation.
final _market = Platform.environment['ORANGE_USD_SANDBOX'];
final independentMarket = _market == 'independent';
final usdSandbox = _market == '1' || independentMarket;

String usdAmount(Object raw) {
  final micros = BigInt.parse(raw.toString());
  final digits = micros.abs().toString().padLeft(7, '0');
  final end = digits.length - 6;
  return '${micros.isNegative ? "-" : ""}USD ${digits.substring(0, end)}.${digits.substring(end)}';
}

String ledgerValue(Object value) =>
    usdSandbox ? usdAmount(value) : value.toString();

String ledgerAmount(Object value, [String legacyUnit = '微积分']) =>
    usdSandbox ? usdAmount(value) : '$value $legacyUnit';

String get ledgerUnit => usdSandbox ? 'USD 测试额度' : '开发微积分';
String get testBalanceLabel => usdSandbox ? 'USD 测试额度' : '测试积分';
String get creditLabel => usdSandbox ? '额度' : '积分';
String get inputUnit => usdSandbox ? 'USD' : '微积分';
String ledgerEdit(String raw) =>
    usdSandbox ? usdAmount(raw).replaceFirst('USD ', '') : raw;

/// Return the exact wire integer. Reject extra decimal places instead of
/// rounding a user's budget or spending limit upward.
String? ledgerInput(String text, {bool? usd}) {
  final dollars = usd ?? usdSandbox;
  if (!(dollars
          ? RegExp(r'^(0|[1-9][0-9]{0,12})(\.[0-9]{1,6})?$')
          : RegExp(r'^(0|[1-9][0-9]{0,18})$'))
      .hasMatch(text)) {
    return null;
  }
  final parts = text.split('.');
  final fraction = parts.length == 2 ? parts.last : '';
  final units = BigInt.parse(
    parts.first + (dollars ? fraction.padRight(6, '0') : ''),
  );
  return units <= BigInt.parse('9223372036854775807') ? units.toString() : null;
}

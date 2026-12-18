// Orange's token meter rounds input and output up separately. No floats.
final tokenPriceScale = BigInt.from(1000);
BigInt tokenCost(String price, BigInt units) =>
    (BigInt.parse(price) * units + tokenPriceScale - BigInt.one) ~/
    tokenPriceScale;

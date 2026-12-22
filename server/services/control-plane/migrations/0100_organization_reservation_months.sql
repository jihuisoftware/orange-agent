-- Historical holds and final charges belong to the UTC month of the original reservation journal.
CREATE INDEX organization_monthly_reservations ON ledger_transactions(owner_id,created_at)
    INCLUDE(business_key) WHERE business_key LIKE 'reserve:%';

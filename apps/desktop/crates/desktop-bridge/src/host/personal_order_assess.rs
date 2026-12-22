use super::*;
impl DeliveryDecision {
    fn valid_for(&self, job: &str) -> bool {
        self.confirmed
            && self.job_id == job
            && match self.action.as_str() {
                "quality" | "charge" | "delivery" => self.ticket.is_none(),
                "withdrawn" | "accepted" => self.ticket.as_deref().is_some_and(ticket_valid),
                _ => false,
            }
    }
}
fn ticket_valid(raw: &str) -> bool {
    Uuid::parse_str(raw).is_ok_and(|v| v.get_version_num() == 4 && v.to_string() == raw)
}
fn amount(raw: &str) -> Result<u128> {
    let n = raw.parse::<i64>().map_err(|_| invalid())?;
    if n < 0 || n.to_string() != raw {
        return Err(invalid());
    }
    Ok(n as u128)
}
fn verify_bill(bill: &MeteredBill, maximum: u128) -> Result<bool> {
    if !valid(&bill.node_id) || !valid(&bill.price_version) || amount(&bill.maximum)? != maximum {
        return Err(invalid());
    }
    let price = |units: &str, rate: &str| -> Result<u128> {
        Ok((amount(units)? * amount(rate)?).div_ceil(1000))
    };
    let calculated = price(&bill.input_units, &bill.input_price)?
        + price(&bill.output_units, &bill.output_price)?;
    let charge = amount(&bill.charge)?;
    Ok(charge <= maximum
        && calculated == charge
        && amount(&bill.platform_fee)? + amount(&bill.provider_pending)? == charge)
}
fn agrees(bill: &MeteredBill, pin: &ApprovedRoute, scope: &str, invocation: &str) -> Result<bool> {
    Ok(pin.basis
        == pin.fingerprint(
            scope,
            invocation,
            [
                &bill.node_id,
                &bill.price_version,
                &bill.input_price,
                &bill.output_price,
                &bill.input_units,
            ],
        )?
        && amount(&bill.output_units)? <= u128::from(pin.output_limit)
        && amount(&bill.platform_fee)? == amount(&bill.charge)? * u128::from(pin.fee_bps) / 10000)
}
pub(crate) async fn read(
    handle: String,
    reference: String,
    invocation: String,
    job: String,
    decision: Option<DeliveryDecision>,
) -> Result<DeliveryAssessment> {
    if !valid(&invocation) || !valid(&job) || decision.as_ref().is_some_and(|d| !d.valid_for(&job))
    {
        return Err(invalid());
    }
    let access = Access::open(handle, reference).await?;
    let service = access.service.clone();
    let id = invocation.clone();
    let expected = job.clone();
    let (binding,maximum,pin)=access.local(move|h|{
        let scope=h.order_state.scope(&service)?;
        let c=db(&h.root)?;
        let maximum:i64=c.query_row("SELECT maximum FROM personal_text_orders WHERE scope=? AND invocation=? AND job=?",
            params![scope,id,expected],|row|row.get(0)).map_err(|_|changed())?;
        let pin=approved_route(&c,&scope,&id)?;
        Ok((scope,u128::try_from(maximum).map_err(|_|invalid())?,pin))
    }).await?;
    let route = format!("assessment/{invocation}");
    if let Some(d) = &decision
        && d.action == "accepted"
    {
        let prior: DeliveryAssessment = access.read(&route, &[]).await?;
        if prior.version != 1
            || prior.invocation_id != invocation
            || prior.job_id != job
            || bookmark_scope(&access.service, &prior.user_id, &prior.owner_id) != binding
            || !prior.verified
            || !verify_bill(&prior.evidence, maximum)?
            || pin
                .as_ref()
                .map(|r| agrees(&prior.evidence, r, &binding, &invocation))
                .transpose()?
                == Some(false)
            || !prior.review.as_ref().is_some_and(|v| {
                Some(&v.ticket) == d.ticket.as_ref()
                    && v.category == "charge"
                    && matches!(v.status.as_str(), "verified" | "accepted")
            })
        {
            return Err(invalid());
        }
    }
    let mut page: DeliveryAssessment = if let Some(d) = &decision {
        access.post(&route, &invocation, d).await?
    } else {
        access.read(&route, &[]).await?
    };
    if page.version != 1
        || page.job_id != job
        || page.invocation_id != invocation
        || bookmark_scope(&access.service, &page.user_id, &page.owner_id) != binding
    {
        return Err(changed());
    }
    page.route_verified = pin
        .as_ref()
        .map(|r| agrees(&page.evidence, r, &binding, &invocation))
        .transpose()?;
    page.verified &= verify_bill(&page.evidence, maximum)? && page.route_verified != Some(false);
    if let Some(t) = &page.review
        && (!ticket_valid(&t.ticket)
            || !matches!(t.category.as_str(), "quality" | "charge" | "delivery")
            || !matches!(
                t.status.as_str(),
                "verified" | "needs_review" | "accepted" | "withdrawn" | "resolved"
            )
            || (matches!(t.status.as_str(), "verified" | "accepted") && t.category != "charge"))
    {
        return Err(invalid());
    }
    if let Some(d) = decision {
        let t = page.review.as_ref().ok_or_else(invalid)?;
        if d.ticket
            .as_ref()
            .is_some_and(|id| id != &t.ticket || t.status != d.action)
            || (d.ticket.is_none() && d.action != t.category)
        {
            return Err(changed());
        }
    }
    let service = access.service.clone();
    access
        .local(move |h| {
            if h.order_state.scope(&service)? != binding {
                return Err(changed());
            }
            Ok(page)
        })
        .await
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn charge_and_split_must_match_independent_rounding() {
        let mut b = MeteredBill {
            node_id: "peer".into(),
            price_version: "p1".into(),
            input_units: "1".into(),
            output_units: "1".into(),
            input_price: "500".into(),
            output_price: "500".into(),
            maximum: "4".into(),
            charge: "2".into(),
            platform_fee: "0".into(),
            provider_pending: "2".into(),
            result_available: true,
        };
        assert!(verify_bill(&b, 4).expect("valid"));
        let mut route = ApprovedRoute {
            basis: String::new(),
            output_limit: 2,
            fee_bps: 2000,
        };
        let terms = ["peer", "p1", "500", "500", "1"];
        route.basis = route.fingerprint("s", "call", terms).expect("hash");
        assert!(agrees(&b, &route, "s", "call").expect("bound"));
        b.node_id = "elsewhere".into();
        assert!(!agrees(&b, &route, "s", "call").expect("wrong device"));
        b.node_id = "peer".into();
        route.fee_bps = 5000;
        route.basis = route.fingerprint("s", "call", terms).expect("hash");
        assert!(!agrees(&b, &route, "s", "call").expect("wrong fee"));
        assert!(verify_bill(&b, 5).is_err());
        b.charge = "1".into();
        b.provider_pending = "1".into();
        assert!(!verify_bill(&b, 4).expect("incorrect rounding"));
        b.charge = "2".into();
        assert!(!verify_bill(&b, 4).expect("split mismatch"));
        b.charge = "-2".into();
        assert!(verify_bill(&b, 4).is_err());
    }
    #[test]
    fn no_ticket_change_without_specific_approval() {
        let mut d = DeliveryDecision {
            job_id: "job".into(),
            action: "accepted".into(),
            confirmed: true,
            ticket: None,
        };
        assert!(!d.valid_for("job"));
        d.ticket = Some(Uuid::new_v4().to_string());
        assert!(d.valid_for("job"));
        assert!(!d.valid_for("other"));
        d.confirmed = false;
        assert!(!d.valid_for("job"));
    }
}

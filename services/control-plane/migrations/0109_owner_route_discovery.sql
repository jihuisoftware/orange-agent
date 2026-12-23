-- The join both filters restricted accounts and leaves this projection non-updatable,
-- including for service logins that have broad DML on the public application schema.
CREATE VIEW public.owner_route_bindings AS
    SELECT b.owner_id,b.state,b.home_domain,b.authority_epoch,b.policy_version
      FROM orange_authority.bindings b JOIN public.owners o USING(owner_id)
     WHERE o.state='active';

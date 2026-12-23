SELECT host_instance_id FROM cloud_pool_hosts h
WHERE enabled AND input_protocol_version=1 AND accepting AND profile_id=$1
    AND (NOT $2 OR runstore_version=1)
    AND live_until>clock_timestamp() AND credential_expires_at>clock_timestamp()
    AND (SELECT count(*) FROM cloud_workspaces w
         WHERE w.host_instance_id=h.host_instance_id AND w.status!='deleted')<max_workspaces
ORDER BY host_instance_id LIMIT 1 FOR UPDATE

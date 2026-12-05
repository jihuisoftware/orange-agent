-- Member functions can only be proposed when selected from one known connector family.
ALTER TABLE cloud_connector_plans DROP CONSTRAINT cloud_connector_plans_check;
ALTER TABLE cloud_connector_plans ADD CONSTRAINT cloud_connector_plans_check CHECK(
 (connector_kind='postgres' AND tool_name IN ('list_views','describe_view','query_view'))
 OR (connector_kind='s3' AND tool_name IN ('list_objects','head_object','read_object'))
 OR (connector_kind='github' AND tool_name IN ('list_repositories','github_read_file','github_list_issues','github_read_issue','github_list_pull_requests','github_read_pull_request'))
 OR (connector_kind='gitlab' AND tool_name IN ('list_projects','gitlab_read_file','gitlab_list_issues','gitlab_read_issue','gitlab_list_merge_requests','gitlab_read_merge_request'))
);

-- Take the lock before reading the legacy heads so an old writer cannot pass between backfill and capture.
LOCK TABLE agent_schedule_drafts IN SHARE ROW EXCLUSIVE MODE;

CREATE FUNCTION schedule_draft_review(snapshot jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE STRICT AS $$
 SELECT jsonb_build_object(
   'template',jsonb_build_object('id',snapshot#>'{template,id}','version',snapshot#>'{template,version}','digest',snapshot#>'{template,digest}'),
   'executor_kind',snapshot#>'{executor,kind}',
   'resource_count',jsonb_array_length(snapshot->'requested_resources'),
   'calendar',jsonb_build_object('time_zone',coalesce(snapshot#>'{calendar,time_zone}','"Asia/Shanghai"'::jsonb),
      'weekdays',snapshot#>'{calendar,weekdays}','first_minute',snapshot#>'{calendar,first_minute}',
      'last_minute',snapshot#>'{calendar,last_minute}','every_minutes',snapshot#>'{calendar,every_minutes}'),
   'per_run_limit',snapshot->'per_run_limit','daily_limit',snapshot->'daily_limit','run_minutes',snapshot->'run_minutes'
 )
$$;

CREATE TABLE agent_schedule_draft_versions(
 owner_id text NOT NULL,
 schedule_id uuid NOT NULL,
 creator_id text NOT NULL,
 revision bigint NOT NULL CHECK(revision>0),
 state text NOT NULL CHECK(state IN('draft','cancelled')),
 capture text NOT NULL CHECK(capture IN('migration_head','change')),
 changed_at timestamptz NOT NULL,
 review jsonb NOT NULL CHECK(jsonb_typeof(review)='object' AND octet_length(review::text)<=16384),
 PRIMARY KEY(owner_id,schedule_id,revision),
 FOREIGN KEY(owner_id,schedule_id,creator_id) REFERENCES agent_schedule_drafts(owner_id,schedule_id,creator_id)
);
INSERT INTO agent_schedule_draft_versions(owner_id,schedule_id,creator_id,revision,state,capture,changed_at,review)
 SELECT owner_id,schedule_id,creator_id,revision,state,'migration_head',updated_at,schedule_draft_review(spec)
 FROM agent_schedule_drafts;

CREATE FUNCTION validate_schedule_version_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF NEW.capture<>'change' OR NOT EXISTS(
   SELECT 1 FROM agent_schedule_drafts d WHERE (d.owner_id,d.schedule_id,d.creator_id,d.revision,d.state,d.updated_at)
     =(NEW.owner_id,NEW.schedule_id,NEW.creator_id,NEW.revision,NEW.state,NEW.changed_at) AND schedule_draft_review(d.spec)=NEW.review
 ) OR (NEW.revision>1 AND NOT EXISTS(SELECT 1 FROM agent_schedule_draft_versions v
   WHERE v.owner_id=NEW.owner_id AND v.schedule_id=NEW.schedule_id AND v.revision=NEW.revision-1))
 THEN RAISE EXCEPTION 'saved version differs from its draft transition' USING ERRCODE='23514'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER validate_schedule_version_insert BEFORE INSERT ON agent_schedule_draft_versions
 FOR EACH ROW EXECUTE FUNCTION validate_schedule_version_insert();

CREATE FUNCTION keep_schedule_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'schedule version is immutable' USING ERRCODE='23514'; END $$;
CREATE TRIGGER keep_schedule_version BEFORE UPDATE OR DELETE ON agent_schedule_draft_versions
 FOR EACH ROW EXECUTE FUNCTION keep_schedule_version();

CREATE FUNCTION capture_schedule_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 INSERT INTO agent_schedule_draft_versions(owner_id,schedule_id,creator_id,revision,state,capture,changed_at,review)
 VALUES(NEW.owner_id,NEW.schedule_id,NEW.creator_id,NEW.revision,NEW.state,'change',NEW.updated_at,schedule_draft_review(NEW.spec));
 RETURN NULL;
END $$;
CREATE TRIGGER capture_schedule_version AFTER INSERT OR UPDATE ON agent_schedule_drafts
 FOR EACH ROW EXECUTE FUNCTION capture_schedule_version();
CREATE TRIGGER keep_schedule_versions_on_truncate BEFORE TRUNCATE ON agent_schedule_draft_versions
 FOR EACH STATEMENT EXECUTE FUNCTION keep_schedule_version();

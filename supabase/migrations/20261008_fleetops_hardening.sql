-- FleetOps hardening migration.
-- Adds atomic enrollment consumption, command validation/claiming, stricter alert semantics,
-- and safer operator actions without modifying the original migration history.

ALTER TABLE public.alerts
  ADD CONSTRAINT alerts_severity_chk CHECK (severity IN ('info','warning','critical')),
  ADD CONSTRAINT alerts_state_chk CHECK (state IN ('firing','resolved'));

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.profiles (id, email, display_name)
  VALUES (NEW.id, NEW.email, COALESCE(NEW.raw_user_meta_data->>'display_name', split_part(NEW.email,'@',1)));

  -- Serialize bootstrap so concurrent first signups cannot both become admin.
  PERFORM pg_advisory_xact_lock(hashtextextended('fleetops-first-admin', 0));
  IF NOT EXISTS (SELECT 1 FROM public.user_roles WHERE role = 'admin') THEN
    INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'admin');
  ELSE
    INSERT INTO public.user_roles (user_id, role) VALUES (NEW.id, 'viewer');
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.consume_enrollment_token(_token_hash text)
RETURNS TABLE (
  id uuid,
  environment text,
  group_id uuid,
  token_prefix text
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE public.enrollment_tokens
  SET used_count = used_count + 1
  WHERE token_hash = _token_hash
    AND revoked_at IS NULL
    AND expires_at > now()
    AND used_count < max_uses
  RETURNING enrollment_tokens.id, enrollment_tokens.environment, enrollment_tokens.group_id, enrollment_tokens.token_prefix;
$$;
REVOKE ALL ON FUNCTION public.consume_enrollment_token(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.consume_enrollment_token(text) TO service_role;

CREATE OR REPLACE FUNCTION public.validate_command_row()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  unit_name text;
BEGIN
  IF TG_OP = 'INSERT' AND NOT EXISTS (SELECT 1 FROM public.nodes WHERE id = NEW.node_id AND enabled = true) THEN
    RAISE EXCEPTION 'Cannot queue a command for a disabled or unknown node';
  END IF;

  IF NEW.action NOT IN (
    'system.uptime',
    'system.disk_usage',
    'system.memory',
    'system.top_processes',
    'service.status',
    'service.restart',
    'agent.collect_facts',
    'node_exporter.restart',
    'system.reboot'
  ) THEN
    RAISE EXCEPTION 'Action is not allow-listed';
  END IF;

  IF NEW.timeout_seconds < 1 OR NEW.timeout_seconds > 600 THEN
    RAISE EXCEPTION 'Command timeout must be between 1 and 600 seconds';
  END IF;

  IF NEW.action IN ('service.restart', 'node_exporter.restart', 'system.reboot')
     AND NULLIF(btrim(NEW.reason), '') IS NULL THEN
    RAISE EXCEPTION 'A reason is required for disruptive operations';
  END IF;

  IF NEW.action IN ('service.status', 'service.restart') THEN
    IF jsonb_typeof(NEW.args) <> 'object'
       OR (CASE WHEN jsonb_typeof(NEW.args) = 'object' THEN (SELECT count(*) FROM jsonb_object_keys(NEW.args)) ELSE -1 END) <> 1
       OR NOT (NEW.args ? 'unit') THEN
      RAISE EXCEPTION 'Service actions accept exactly one unit argument';
    END IF;
    unit_name := NEW.args ->> 'unit';
    IF unit_name IS NULL OR unit_name !~ '^[A-Za-z0-9_.@:-]+(\.service)?$' THEN
      RAISE EXCEPTION 'Invalid systemd unit name';
    END IF;
  ELSIF NEW.args <> '{}'::jsonb AND NEW.args <> '[]'::jsonb THEN
    RAISE EXCEPTION 'This action does not accept arguments';
  END IF;

  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS commands_validate_before_insert ON public.commands;
CREATE TRIGGER commands_validate_before_insert
BEFORE INSERT OR UPDATE ON public.commands
FOR EACH ROW EXECUTE FUNCTION public.validate_command_row();

CREATE OR REPLACE FUNCTION public.audit_command_queued()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.audit_logs(actor_id, actor_label, action, target_type, target_id, details)
  VALUES (
    auth.uid(),
    COALESCE((SELECT email FROM public.profiles WHERE id = auth.uid()), 'operator'),
    'command.queued',
    'command',
    NEW.id::text,
    jsonb_build_object('node_id', NEW.node_id, 'action', NEW.action, 'reason', NEW.reason, 'timeout_seconds', NEW.timeout_seconds)
  );
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS commands_audit_after_insert ON public.commands;
CREATE TRIGGER commands_audit_after_insert
AFTER INSERT ON public.commands
FOR EACH ROW EXECUTE FUNCTION public.audit_command_queued();

CREATE OR REPLACE FUNCTION public.claim_agent_commands(_node_id uuid, _limit integer DEFAULT 5)
RETURNS TABLE (
  id uuid,
  action text,
  args jsonb,
  timeout_seconds integer,
  idempotency_key text,
  attempt integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  WITH candidates AS (
    SELECT c.id
    FROM public.commands c
    JOIN public.nodes n ON n.id = c.node_id
    WHERE c.node_id = _node_id
      AND c.status = 'queued'
      AND n.enabled = true
    ORDER BY c.queued_at ASC
    LIMIT LEAST(GREATEST(COALESCE(_limit, 5), 1), 20)
    FOR UPDATE SKIP LOCKED
  ), claimed AS (
    UPDATE public.commands c
    SET status = 'dispatched', dispatched_at = now(), attempt = c.attempt + 1, updated_at = now()
    FROM candidates x
    WHERE c.id = x.id
    RETURNING c.id, c.action, c.args, c.timeout_seconds, c.idempotency_key, c.attempt
  )
  SELECT * FROM claimed;
END;
$$;
REVOKE ALL ON FUNCTION public.claim_agent_commands(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_agent_commands(uuid, integer) TO service_role;

CREATE OR REPLACE FUNCTION public.set_user_role(_target_user_id uuid, _role public.app_role)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'Admin role required';
  END IF;
  IF _target_user_id = auth.uid() AND _role <> 'admin' THEN
    RAISE EXCEPTION 'The last admin cannot remove their own admin access';
  END IF;
  DELETE FROM public.user_roles WHERE user_id = _target_user_id;
  INSERT INTO public.user_roles(user_id, role) VALUES (_target_user_id, _role);
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.set_user_role(uuid, public.app_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_user_role(uuid, public.app_role) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.acknowledge_alert(_alert_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NOT public.can_operate(auth.uid()) THEN
    RAISE EXCEPTION 'Operator role required';
  END IF;
  UPDATE public.alerts
  SET acknowledged_at = COALESCE(acknowledged_at, now()), acknowledged_by = COALESCE(acknowledged_by, auth.uid())
  WHERE id = _alert_id AND state = 'firing';
  RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION public.acknowledge_alert(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.acknowledge_alert(uuid) TO authenticated, service_role;

DROP POLICY IF EXISTS "operators ack alerts" ON public.alerts;

CREATE OR REPLACE FUNCTION public.evaluate_node_availability()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  n record;
  h record;
  cpu_sev text;
  mem_sev text;
  disk_sev text;
  existing uuid;
BEGIN
  UPDATE public.nodes n
  SET status = 'offline'
  WHERE n.enabled
    AND n.status IN ('online','degraded','recovering','unknown')
    AND (n.last_heartbeat_at IS NULL OR n.last_heartbeat_at < now() - make_interval(secs => greatest(n.heartbeat_interval_seconds,5) * 4));

  INSERT INTO public.alerts (node_id, severity, rule, summary, detail)
  SELECT n.id, 'critical', 'NodeOffline', n.hostname || ' is offline', 'No heartbeat within the failure threshold.'
  FROM public.nodes n
  WHERE n.status = 'offline' AND n.enabled
    AND NOT EXISTS (
      SELECT 1 FROM public.alerts a WHERE a.node_id = n.id AND a.rule = 'NodeOffline' AND a.state = 'firing'
    );

  UPDATE public.alerts a
  SET state = 'resolved', resolved_at = COALESCE(resolved_at, now())
  WHERE a.rule = 'NodeOffline' AND a.state = 'firing'
    AND EXISTS (
      SELECT 1 FROM public.nodes n
      WHERE n.id = a.node_id AND n.status IN ('online','degraded','recovering')
    );

  FOR n IN SELECT id, hostname FROM public.nodes WHERE enabled LOOP
    SELECT * INTO h
    FROM public.heartbeats hb
    WHERE hb.node_id = n.id
    ORDER BY hb.received_at DESC
    LIMIT 1;
    IF NOT FOUND THEN
      CONTINUE;
    END IF;

    cpu_sev := CASE WHEN h.cpu_percent >= 95 THEN 'critical' WHEN h.cpu_percent >= 80 THEN 'warning' ELSE NULL END;
    mem_sev := CASE WHEN h.memory_percent >= 95 THEN 'critical' WHEN h.memory_percent >= 80 THEN 'warning' ELSE NULL END;
    disk_sev := CASE WHEN h.disk_percent >= 95 THEN 'critical' WHEN h.disk_percent >= 90 THEN 'warning' ELSE NULL END;

    -- CPU alert with hysteresis: clear below 75%.
    SELECT id INTO existing FROM public.alerts WHERE node_id = n.id AND rule = 'HighCPU' AND state = 'firing' ORDER BY started_at DESC LIMIT 1;
    IF cpu_sev IS NOT NULL THEN
      IF existing IS NULL THEN
        INSERT INTO public.alerts(node_id, severity, rule, summary, detail)
        VALUES(n.id, cpu_sev, 'HighCPU', n.hostname || ' CPU utilization is high', format('Latest CPU utilization: %s%%.', round(h.cpu_percent::numeric, 1)));
      ELSE
        UPDATE public.alerts SET severity = cpu_sev, detail = format('Latest CPU utilization: %s%%.', round(h.cpu_percent::numeric, 1)) WHERE id = existing;
      END IF;
    ELSIF existing IS NOT NULL AND h.cpu_percent < 75 THEN
      UPDATE public.alerts SET state = 'resolved', resolved_at = now() WHERE id = existing;
    END IF;

    -- Memory alert with hysteresis: clear below 75%.
    existing := NULL;
    SELECT id INTO existing FROM public.alerts WHERE node_id = n.id AND rule = 'HighMemory' AND state = 'firing' ORDER BY started_at DESC LIMIT 1;
    IF mem_sev IS NOT NULL THEN
      IF existing IS NULL THEN
        INSERT INTO public.alerts(node_id, severity, rule, summary, detail)
        VALUES(n.id, mem_sev, 'HighMemory', n.hostname || ' memory utilization is high', format('Latest memory utilization: %s%%.', round(h.memory_percent::numeric, 1)));
      ELSE
        UPDATE public.alerts SET severity = mem_sev, detail = format('Latest memory utilization: %s%%.', round(h.memory_percent::numeric, 1)) WHERE id = existing;
      END IF;
    ELSIF existing IS NOT NULL AND h.memory_percent < 75 THEN
      UPDATE public.alerts SET state = 'resolved', resolved_at = now() WHERE id = existing;
    END IF;

    -- Disk alert with hysteresis: clear below 85%.
    existing := NULL;
    SELECT id INTO existing FROM public.alerts WHERE node_id = n.id AND rule = 'HighDisk' AND state = 'firing' ORDER BY started_at DESC LIMIT 1;
    IF disk_sev IS NOT NULL THEN
      IF existing IS NULL THEN
        INSERT INTO public.alerts(node_id, severity, rule, summary, detail)
        VALUES(n.id, disk_sev, 'HighDisk', n.hostname || ' disk utilization is high', format('Latest disk utilization: %s%%.', round(h.disk_percent::numeric, 1)));
      ELSE
        UPDATE public.alerts SET severity = disk_sev, detail = format('Latest disk utilization: %s%%.', round(h.disk_percent::numeric, 1)) WHERE id = existing;
      END IF;
    ELSIF existing IS NOT NULL AND h.disk_percent < 85 THEN
      UPDATE public.alerts SET state = 'resolved', resolved_at = now() WHERE id = existing;
    END IF;
  END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION public.evaluate_node_availability() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.evaluate_node_availability() TO authenticated, service_role;

-- Remove broad authenticated UPDATE access from control-plane tables. Mutations
-- initiated by operators use narrow SECURITY DEFINER functions; agent changes
-- use service_role. This prevents direct client-side state forgery.
REVOKE UPDATE ON public.commands FROM authenticated;
DROP POLICY IF EXISTS "operators update commands" ON public.commands;

REVOKE UPDATE ON public.alerts FROM authenticated;

REVOKE UPDATE ON public.nodes FROM authenticated;
DROP POLICY IF EXISTS "operators update nodes" ON public.nodes;

CREATE OR REPLACE FUNCTION public.set_node_enabled(_node_id uuid, _enabled boolean)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  old_enabled boolean;
  old_status public.node_status;
BEGIN
  IF NOT public.can_operate(auth.uid()) THEN
    RAISE EXCEPTION 'Operator role required';
  END IF;

  SELECT enabled, status INTO old_enabled, old_status
  FROM public.nodes
  WHERE id = _node_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Node not found';
  END IF;

  IF old_enabled = _enabled THEN
    RETURN true;
  END IF;

  UPDATE public.nodes
  SET
    enabled = _enabled,
    status = CASE WHEN _enabled THEN 'unknown'::public.node_status ELSE 'disabled'::public.node_status END,
    updated_at = now()
  WHERE id = _node_id;

  IF NOT _enabled THEN
    UPDATE public.commands
    SET status = 'cancelled', finished_at = now(), error = 'Cancelled because the node was disabled'
    WHERE node_id = _node_id AND status = 'queued';
    UPDATE public.alerts
    SET state = 'resolved', resolved_at = COALESCE(resolved_at, now()), detail = 'Resolved because the node was disabled.'
    WHERE node_id = _node_id AND state = 'firing';
  END IF;

  INSERT INTO public.audit_logs(actor_id, actor_label, action, target_type, target_id, details)
  VALUES (
    auth.uid(),
    COALESCE((SELECT email FROM public.profiles WHERE id = auth.uid()), 'operator'),
    CASE WHEN _enabled THEN 'node.enabled' ELSE 'node.disabled' END,
    'node',
    _node_id::text,
    jsonb_build_object('previous_enabled', old_enabled, 'previous_status', old_status::text, 'enabled', _enabled)
  );
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.set_node_enabled(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_node_enabled(uuid, boolean) TO authenticated, service_role;

-- Keep audit logs append-only from normal authenticated clients. Console actions
-- record audit entries through security-definer mutations/triggers instead.
REVOKE INSERT ON public.audit_logs FROM authenticated;
DROP POLICY IF EXISTS "authenticated append audit" ON public.audit_logs;

CREATE OR REPLACE FUNCTION public.create_enrollment_token(
  _token_hash text,
  _token_prefix text,
  _label text,
  _environment text,
  _expires_at timestamptz,
  _max_uses integer,
  _group_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  token_id uuid;
BEGIN
  IF NOT public.can_operate(auth.uid()) THEN
    RAISE EXCEPTION 'Operator role required';
  END IF;
  IF _token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid token hash';
  END IF;
  IF _token_prefix IS NULL OR length(_token_prefix) < 4 OR length(_token_prefix) > 24 THEN
    RAISE EXCEPTION 'Invalid token prefix';
  END IF;
  IF _environment IS NULL OR length(trim(_environment)) = 0 OR length(_environment) > 64 THEN
    RAISE EXCEPTION 'Invalid environment';
  END IF;
  IF _expires_at <= now() OR _expires_at > now() + interval '720 hours' THEN
    RAISE EXCEPTION 'Invalid expiration';
  END IF;
  IF _max_uses < 1 OR _max_uses > 500 THEN
    RAISE EXCEPTION 'max_uses must be between 1 and 500';
  END IF;
  IF _group_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.node_groups WHERE id = _group_id) THEN
    RAISE EXCEPTION 'Node group not found';
  END IF;

  INSERT INTO public.enrollment_tokens(
    token_hash, token_prefix, label, environment, group_id, max_uses, created_by, expires_at
  )
  VALUES (
    _token_hash, _token_prefix, NULLIF(trim(_label), ''), trim(_environment), _group_id, _max_uses, auth.uid(), _expires_at
  )
  RETURNING id INTO token_id;

  INSERT INTO public.audit_logs(actor_id, actor_label, action, target_type, target_id, details)
  VALUES (
    auth.uid(),
    COALESCE((SELECT email FROM public.profiles WHERE id = auth.uid()), 'operator'),
    'enrollment_token.created',
    'enrollment_token',
    token_id::text,
    jsonb_build_object('token_prefix', _token_prefix, 'environment', trim(_environment), 'max_uses', _max_uses)
  );
  RETURN token_id;
END;
$$;
REVOKE ALL ON FUNCTION public.create_enrollment_token(text,text,text,text,timestamptz,integer,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_enrollment_token(text,text,text,text,timestamptz,integer,uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.revoke_enrollment_token(_token_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  changed boolean;
BEGIN
  IF NOT public.can_operate(auth.uid()) THEN
    RAISE EXCEPTION 'Operator role required';
  END IF;
  UPDATE public.enrollment_tokens
  SET revoked_at = COALESCE(revoked_at, now())
  WHERE id = _token_id AND revoked_at IS NULL;
  changed := FOUND;
  IF changed THEN
    INSERT INTO public.audit_logs(actor_id, actor_label, action, target_type, target_id, details)
    VALUES (
      auth.uid(),
      COALESCE((SELECT email FROM public.profiles WHERE id = auth.uid()), 'operator'),
      'enrollment_token.revoked',
      'enrollment_token',
      _token_id::text,
      '{}'::jsonb
    );
  END IF;
  RETURN changed;
END;
$$;
REVOKE ALL ON FUNCTION public.revoke_enrollment_token(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_enrollment_token(uuid) TO authenticated, service_role;

REVOKE INSERT, UPDATE ON public.enrollment_tokens FROM authenticated;
DROP POLICY IF EXISTS "operators create tokens" ON public.enrollment_tokens;
DROP POLICY IF EXISTS "operators revoke tokens" ON public.enrollment_tokens;

-- Record privileged role and alert mutations in the same append-only audit trail.
CREATE OR REPLACE FUNCTION public.set_user_role(_target_user_id uuid, _role public.app_role)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  previous_roles text[];
BEGIN
  IF NOT public.has_role(auth.uid(), 'admin') THEN
    RAISE EXCEPTION 'Admin role required';
  END IF;
  IF _target_user_id = auth.uid() AND _role <> 'admin' THEN
    RAISE EXCEPTION 'The last admin cannot remove their own admin access';
  END IF;
  SELECT COALESCE(array_agg(role::text ORDER BY role::text), ARRAY[]::text[]) INTO previous_roles
  FROM public.user_roles WHERE user_id = _target_user_id;
  DELETE FROM public.user_roles WHERE user_id = _target_user_id;
  INSERT INTO public.user_roles(user_id, role) VALUES (_target_user_id, _role);
  INSERT INTO public.audit_logs(actor_id, actor_label, action, target_type, target_id, details)
  VALUES (
    auth.uid(),
    COALESCE((SELECT email FROM public.profiles WHERE id = auth.uid()), 'admin'),
    'user_role.changed',
    'user',
    _target_user_id::text,
    jsonb_build_object('previous_roles', previous_roles, 'new_role', _role::text)
  );
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.set_user_role(uuid, public.app_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_user_role(uuid, public.app_role) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.acknowledge_alert(_alert_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  changed boolean;
BEGIN
  IF NOT public.can_operate(auth.uid()) THEN
    RAISE EXCEPTION 'Operator role required';
  END IF;
  UPDATE public.alerts
  SET acknowledged_at = COALESCE(acknowledged_at, now()), acknowledged_by = COALESCE(acknowledged_by, auth.uid())
  WHERE id = _alert_id AND state = 'firing' AND acknowledged_at IS NULL;
  changed := FOUND;
  IF changed THEN
    INSERT INTO public.audit_logs(actor_id, actor_label, action, target_type, target_id, details)
    VALUES (
      auth.uid(),
      COALESCE((SELECT email FROM public.profiles WHERE id = auth.uid()), 'operator'),
      'alert.acknowledged',
      'alert',
      _alert_id::text,
      '{}'::jsonb
    );
  END IF;
  RETURN changed;
END;
$$;
REVOKE ALL ON FUNCTION public.acknowledge_alert(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.acknowledge_alert(uuid) TO authenticated, service_role;

-- Role changes are also performed only through set_user_role(); keep the table
-- readable for the console but not directly mutable by authenticated clients.
REVOKE INSERT, UPDATE, DELETE ON public.user_roles FROM authenticated;
DROP POLICY IF EXISTS "admins manage roles" ON public.user_roles;

-- Queue commands only through a narrow privileged mutation. The UI should never
-- be able to forge requested_by, target state, or bypass the policy layer.
CREATE OR REPLACE FUNCTION public.queue_command(
  _node_id uuid,
  _action text,
  _args jsonb DEFAULT '{}'::jsonb,
  _reason text DEFAULT NULL,
  _timeout_seconds integer DEFAULT 60,
  _idempotency_key text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  command_id uuid;
  clean_reason text := NULLIF(btrim(_reason), '');
  idem text := COALESCE(NULLIF(btrim(_idempotency_key), ''), gen_random_uuid()::text);
BEGIN
  IF NOT public.can_operate(auth.uid()) THEN
    RAISE EXCEPTION 'Operator role required';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.nodes WHERE id = _node_id AND enabled = true) THEN
    RAISE EXCEPTION 'Cannot queue a command for a disabled or unknown node';
  END IF;
  IF _action IN ('service.restart', 'node_exporter.restart', 'system.reboot') AND clean_reason IS NULL THEN
    RAISE EXCEPTION 'A reason is required for disruptive operations';
  END IF;

  INSERT INTO public.commands(node_id, action, args, idempotency_key, requested_by, reason, timeout_seconds)
  VALUES (_node_id, _action, COALESCE(_args, '{}'::jsonb), idem, auth.uid(), clean_reason, COALESCE(_timeout_seconds, 60))
  ON CONFLICT (node_id, idempotency_key) DO NOTHING
  RETURNING id INTO command_id;

  IF command_id IS NULL THEN
    SELECT id INTO command_id FROM public.commands WHERE node_id = _node_id AND idempotency_key = idem;
  END IF;
  RETURN command_id;
END;
$$;
REVOKE ALL ON FUNCTION public.queue_command(uuid,text,jsonb,text,integer,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.queue_command(uuid,text,jsonb,text,integer,text) TO authenticated, service_role;
REVOKE INSERT ON public.commands FROM authenticated;
DROP POLICY IF EXISTS "operators queue commands" ON public.commands;

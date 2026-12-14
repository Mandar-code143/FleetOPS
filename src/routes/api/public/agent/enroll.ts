import { createFileRoute } from "@tanstack/react-router";
import { z } from "zod";

const Body = z.object({
  token: z
    .string()
    .min(16)
    .max(200)
    .regex(/^fo_[0-9a-f]+$/i),
  hostname: z
    .string()
    .min(1)
    .max(253)
    .regex(/^[A-Za-z0-9._-]+$/),
  address: z.string().max(100).optional(),
  os: z.string().max(100).optional(),
  os_version: z.string().max(100).optional(),
  kernel: z.string().max(200).optional(),
  architecture: z.string().max(50).optional(),
  agent_version: z.string().max(50).optional(),
  protocol_version: z.string().max(20).optional(),
  fingerprint: z.string().max(200).optional(),
  boot_time: z.string().max(50).optional(),
  node_exporter_port: z.number().int().min(1).max(65535).optional(),
  capabilities: z.array(z.string().max(64)).max(50).optional(),
  labels: z.record(z.string().max(64), z.string().max(200)).optional(),
});

function isIpv4Address(value: string): boolean {
  const parts = value.split(".");
  return parts.length === 4 && parts.every((part) => /^\d{1,3}$/.test(part) && Number(part) <= 255);
}

export const Route = createFileRoute("/api/public/agent/enroll")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const api = await import("@/lib/agent-api.server");
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const raw = await api.parseJson(request);
        const parsed = Body.safeParse(raw);
        if (!parsed.success)
          return api.fail("Invalid enrollment payload", 400, { issues: parsed.error.issues });
        const b = parsed.data;
        if (b.address && !isIpv4Address(b.address)) {
          return api.fail("Node address must be a valid IPv4 address", 400);
        }

        const hash = await api.sha256Hex(b.token);
        const { data: consumed, error: tokenError } = await supabaseAdmin.rpc(
          "consume_enrollment_token",
          { _token_hash: hash },
        );
        if (tokenError) return api.fail("Enrollment service unavailable", 503);
        const tok = consumed?.[0];
        if (!tok) return api.fail("Invalid, expired, revoked, or exhausted enrollment token", 401);

        // Re-enrollment of the same fingerprint reuses the node record (idempotent).
        let nodeId: string | null = null;
        if (b.fingerprint) {
          const { data: existing } = await supabaseAdmin
            .from("nodes")
            .select("id")
            .eq("fingerprint", b.fingerprint)
            .maybeSingle();
          nodeId = existing?.id ?? null;
        }
        const reEnrolled = Boolean(nodeId);

        const fields = {
          hostname: b.hostname,
          address: b.address ?? null,
          os: b.os ?? null,
          os_version: b.os_version ?? null,
          kernel: b.kernel ?? null,
          architecture: b.architecture ?? null,
          agent_version: b.agent_version ?? null,
          protocol_version: b.protocol_version ?? "1",
          fingerprint: b.fingerprint ?? null,
          boot_time: b.boot_time ?? null,
          node_exporter_port: b.node_exporter_port ?? 9100,
          capabilities: (b.capabilities ?? []) as never,
          labels: (b.labels ?? {}) as never,
          environment: tok.environment,
          group_id: tok.group_id,
          status: "online" as const,
          last_heartbeat_at: new Date().toISOString(),
        };

        if (nodeId) {
          const { error } = await supabaseAdmin.from("nodes").update(fields).eq("id", nodeId);
          if (error) return api.fail("Could not update node", 500);
        } else {
          const { data, error } = await supabaseAdmin
            .from("nodes")
            .insert(fields)
            .select("id")
            .single();
          if (error || !data) return api.fail("Could not register node", 500);
          nodeId = data.id;
        }

        const agentKey = api.randomToken(32);
        const keyHash = await api.sha256Hex(agentKey);
        const { error: sErr } = await supabaseAdmin.from("node_secrets").upsert({
          node_id: nodeId,
          agent_key_hash: keyHash,
          rotated_at: new Date().toISOString(),
        });
        if (sErr) return api.fail("Could not store agent credentials", 500);

        await api.audit("node.enrolled", "node", nodeId, {
          hostname: b.hostname,
          token_prefix: tok.token_prefix,
          reenrolled: reEnrolled,
        });

        return api.json(
          {
            node_id: nodeId,
            agent_key: agentKey,
            heartbeat_interval_seconds: 15,
            protocol_version: "1",
          },
          201,
        );
      },
    },
  },
});

import { createFileRoute } from "@tanstack/react-router";
import { z } from "zod";

const pct = z
  .number()
  .finite()
  .min(0)
  .max(100)
  .nullable()
  .optional()
  .transform((v) => v ?? null);
const counter = z
  .number()
  .finite()
  .int()
  .nonnegative()
  .nullable()
  .optional()
  .transform((v) => v ?? null);
const load = z
  .number()
  .finite()
  .nonnegative()
  .nullable()
  .optional()
  .transform((v) => v ?? null);

const Body = z.object({
  cpu_percent: pct,
  memory_percent: pct,
  disk_percent: pct,
  memory_used_bytes: counter,
  memory_total_bytes: counter,
  disk_used_bytes: counter,
  disk_total_bytes: counter,
  load1: load,
  load5: load,
  load15: load,
  uptime_seconds: counter,
  net_rx_bytes: counter,
  net_tx_bytes: counter,
  reported_health: z.enum(["healthy", "degraded", "unhealthy"]).optional(),
  agent_version: z.string().max(50).optional(),
  address: z.string().max(100).optional(),
  payload: z.record(z.string(), z.unknown()).optional(),
});

function isIpv4Address(value: string): boolean {
  const parts = value.split(".");
  return parts.length === 4 && parts.every((part) => /^\d{1,3}$/.test(part) && Number(part) <= 255);
}

export const Route = createFileRoute("/api/public/agent/heartbeat")({
  server: {
    handlers: {
      POST: async ({ request }) => {
        const api = await import("@/lib/agent-api.server");
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const auth = await api.authenticateNode(request);
        if ("response" in auth) return auth.response;
        const parsed = Body.safeParse(await api.parseJson(request));
        if (!parsed.success)
          return api.fail("Invalid heartbeat payload", 400, { issues: parsed.error.issues });
        const { agent_version, address, payload, ...m } = parsed.data;
        if (address && !isIpv4Address(address))
          return api.fail("Node address must be a valid IPv4 address", 400);
        if (payload && JSON.stringify(payload).length > 16384)
          return api.fail("Heartbeat payload too large", 413);
        const nodeId = auth.node.nodeId;
        const now = new Date().toISOString();

        const { data: prev, error: prevError } = await supabaseAdmin
          .from("nodes")
          .select("status")
          .eq("id", nodeId)
          .single();
        if (prevError || !prev) return api.fail("Node disappeared", 404);

        const { error } = await supabaseAdmin.from("heartbeats").insert({
          node_id: nodeId,
          ...m,
          reported_health: m.reported_health ?? "healthy",
          payload: (payload ?? {}) as never,
          received_at: now,
        });
        if (error) return api.fail("Could not store heartbeat", 500);

        const unhealthy = m.reported_health === "degraded" || m.reported_health === "unhealthy";
        let status: "online" | "degraded" | "recovering" = unhealthy ? "degraded" : "online";
        if (!unhealthy && prev.status === "offline") status = "recovering";
        else if (!unhealthy && prev.status === "recovering") status = "online";

        const { error: nodeError } = await supabaseAdmin
          .from("nodes")
          .update({
            last_heartbeat_at: now,
            last_metrics_at: now,
            status,
            ...(agent_version ? { agent_version } : {}),
            ...(address ? { address } : {}),
          })
          .eq("id", nodeId);
        if (nodeError) return api.fail("Could not update node", 500);

        if (prev.status === "offline") {
          await api.audit("node.recovered", "node", nodeId, { previous: prev.status, status });
        }

        // Opportunistic evaluation keeps single-node labs responsive. Production deployments
        // should also invoke the independent cron endpoint so a completely silent fleet is detected.
        await supabaseAdmin.rpc("evaluate_node_availability");

        return api.json({ ok: true, server_time: now, status });
      },
    },
  },
});

import { createFileRoute } from "@tanstack/react-router";

/** Agent polling endpoint. Claims commands atomically so concurrent polls cannot double-dispatch work. */
export const Route = createFileRoute("/api/public/agent/commands")({
  server: {
    handlers: {
      GET: async ({ request }) => {
        const api = await import("@/lib/agent-api.server");
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const auth = await api.authenticateNode(request);
        if ("response" in auth) return auth.response;
        const nodeId = auth.node.nodeId;
        const now = new Date();

        // Expire commands that have stayed dispatched/running beyond their bounded deadline.
        const { data: stale } = await supabaseAdmin
          .from("commands")
          .select("id,dispatched_at,timeout_seconds")
          .eq("node_id", nodeId)
          .in("status", ["dispatched", "running"]);
        for (const c of stale ?? []) {
          const deadline = c.dispatched_at
            ? new Date(c.dispatched_at).getTime() + (c.timeout_seconds + 30) * 1000
            : 0;
          if (deadline && now.getTime() > deadline) {
            await supabaseAdmin
              .from("commands")
              .update({
                status: "timed_out",
                finished_at: now.toISOString(),
                error: "No result before timeout",
              })
              .eq("id", c.id)
              .in("status", ["dispatched", "running"]);
          }
        }

        const { data: queued, error } = await supabaseAdmin.rpc("claim_agent_commands", {
          _node_id: nodeId,
          _limit: 5,
        });
        if (error) return api.fail("Could not claim commands", 500);
        return api.json({ commands: queued ?? [] });
      },
    },
  },
});

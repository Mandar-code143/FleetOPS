import { createFileRoute } from "@tanstack/react-router";
import { z } from "zod";

const Body = z.object({
  status: z.enum(["running", "succeeded", "failed", "timed_out", "rejected"]),
  attempt: z.number().int().min(1),
  exit_code: z.number().int().nullable().optional(),
  stdout: z.string().max(65536).optional(),
  stderr: z.string().max(65536).optional(),
  error: z.string().max(2000).optional(),
  duration_ms: z.number().int().min(0).max(86_400_000).optional(),
});

export const Route = createFileRoute("/api/public/agent/commands/$commandId/result")({
  server: {
    handlers: {
      POST: async ({ request, params }) => {
        const api = await import("@/lib/agent-api.server");
        const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
        const auth = await api.authenticateNode(request);
        if ("response" in auth) return auth.response;
        if (!/^[0-9a-f-]{36}$/i.test(params.commandId)) return api.fail("Bad command id", 400);
        const parsed = Body.safeParse(await api.parseJson(request));
        if (!parsed.success)
          return api.fail("Invalid result payload", 400, { issues: parsed.error.issues });

        const { data: cmd } = await supabaseAdmin
          .from("commands")
          .select("id,node_id,status,action,attempt")
          .eq("id", params.commandId)
          .maybeSingle();
        if (!cmd || cmd.node_id !== auth.node.nodeId) return api.fail("Unknown command", 404);

        const terminal = ["succeeded", "failed", "timed_out", "cancelled", "rejected"];
        if (terminal.includes(cmd.status)) return api.json({ ok: true, duplicate: true });
        if (parsed.data.attempt !== cmd.attempt) return api.fail("Stale command attempt", 409);
        if (parsed.data.status === "running" && cmd.status === "running") {
          return api.json({ ok: true, duplicate: true });
        }
        if (parsed.data.status === "running" && !["dispatched", "running"].includes(cmd.status)) {
          return api.fail(`Illegal transition from ${cmd.status} to running`, 409);
        }
        if (parsed.data.status !== "running" && !["dispatched", "running"].includes(cmd.status)) {
          return api.fail(`Illegal transition from ${cmd.status}`, 409);
        }

        const b = parsed.data;
        const now = new Date().toISOString();
        const update =
          b.status === "running"
            ? { status: "running" as const, started_at: now }
            : {
                status: b.status,
                finished_at: now,
                exit_code: b.exit_code ?? null,
                stdout: b.stdout ?? null,
                stderr: b.stderr ?? null,
                error: b.error ?? null,
                duration_ms: b.duration_ms ?? null,
              };
        const { error } = await supabaseAdmin
          .from("commands")
          .update(update)
          .eq("id", cmd.id)
          .eq("attempt", cmd.attempt);
        if (error) return api.fail("Could not store command result", 500);

        if (b.status !== "running") {
          await api.audit("command.completed", "command", cmd.id, {
            action: cmd.action,
            status: b.status,
            attempt: cmd.attempt,
            exit_code: b.exit_code ?? null,
          });
        }
        return api.json({ ok: true });
      },
    },
  },
});

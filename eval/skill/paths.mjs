// Keep the other attempts, grader and checkout out of the model's context.
import { resolve, sep } from "node:path";

export default function paths(pi) {
  pi.on("tool_call", async (event, ctx) => {
    const input = event.input.path ?? ".";
    if (/^[@~]|^file:/.test(input)) {
      return { block: true, reason: "Use project paths." };
    }
    const path = resolve(ctx.cwd, input);
    const write = event.toolName === "write" || event.toolName === "edit";
    if (
      write
        ? path !== resolve(ctx.cwd, "src/root.zig")
        : path !== ctx.cwd && !path.startsWith(ctx.cwd + sep)
    ) {
      return { block: true, reason: "Stay inside the starter. Edit only src/root.zig." };
    }
  });
}

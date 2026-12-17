// Usage: run.sh serve DIR, then `. DIR/env.sh; SERVE_DIR=DIR MCP_SDK=... node sdk-client.mjs`.
// Drives the bridge with the official MCP TypeScript SDK's Streamable HTTP client.
const SDK = process.env.MCP_SDK; // path to an installed @modelcontextprotocol/sdk
const { Client } = await import(`${SDK}/dist/esm/client/index.js`);
const { StreamableHTTPClientTransport } = await import(`${SDK}/dist/esm/client/streamableHttp.js`);
import { writeFileSync } from "node:fs";
const env = process.env;
const transport = new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${env.TAKO_PORT}/mcp`), {
  requestInit: { headers: { "X-HT-Session": env.HT_SESSION_ID, Authorization: `Bearer ${env.HT_HOOK_TOKEN}` } },
});
const client = new Client({ name: "probe", version: "0" });
const channel = new Promise((resolve) => {
  client.fallbackNotificationHandler = async (n) => { if (n.method === "notifications/claude/channel") resolve(n.params.content); };
});
await client.connect(transport);
console.log("server:", JSON.stringify(client.getServerVersion()), "channel cap:", !!client.getServerCapabilities()?.experimental?.["claude/channel"]);
const { tools } = await client.listTools();
console.log("tools:", tools.length, tools.map((t) => t.name).join(","));
const r = await client.callTool({ name: "set_status", arguments: { text: "from sdk" } });
console.log("call:", JSON.stringify(r));
await new Promise((r) => setTimeout(r, 1000));
writeFileSync(`${process.env.SERVE_DIR}/push`, "Message from @web: hello over SSE");
const got = await Promise.race([channel, new Promise((r) => setTimeout(() => r("TIMEOUT"), 8000))]);
console.log("channel:", got);
await client.close();
